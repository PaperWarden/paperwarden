//! Scanning a photographed page into a PDF in another process (#117).
//!
//! As for OCR, the job runs here, in the app process: the photo is staged
//! into an isolated workspace and its type is checked; only the correction
//! leaves the process. The processor hands the staged copy and the empty
//! output to `engine`, a Dart callback that passes them to the platform's
//! isolated service, where the photo is decoded, corrected and written as a
//! one-page PDF (`paperwarden_scan::service`). The PDF must pass
//! PaperWarden's pre-check here before it is exported.

use std::path::Path;

use flutter_rust_bridge::DartFnFuture;
use paperwarden_core::engine::{
    EngineError, Interruption, OutputVerifier, ProcessContext, Processor,
};
use paperwarden_core::validation::Rejection;
use paperwarden_core::{JobLimits, JobRunner, Operation};
use paperwarden_pdf_scan::{scan as precheck_pdf, ScanLimits};
use paperwarden_service::{ServiceStatus, DEFAULT_MEMORY_BUDGET, MAX_TIME_LIMIT};

use super::ocr::ImageType;
use super::probe::{BridgeError, CancelHandle};
use super::render::{job_error, job_id, report_error, EngineEnd, EngineOutcome};

/// What the service makes of a photo: a corrected scan (#117), or the
/// picture kept as it is on a page (Images to PDF, #121).
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ScanMode {
    /// Find, flatten, straighten and whiten the page in the photo.
    Correct,
    /// Keep the picture, on a page the shape of the image.
    FitImage,
    /// Keep the picture, on A4 paper with a margin.
    A4,
    /// Keep the picture, on US Letter paper with a margin.
    Letter,
}

impl ScanMode {
    /// The code the service reads (`paperwarden_scan::service::ScanMode`).
    pub fn code(self) -> i32 {
        match self {
            Self::Correct => 0,
            Self::FitImage => 1,
            Self::A4 => 2,
            Self::Letter => 3,
        }
    }
}

/// What the scan service is asked to do. Paths are inside the job's
/// workspace: the staged copy, never the original, and an output file that
/// already exists and is empty.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ScanServiceRequest {
    /// The staged copy of the photo.
    pub input: String,
    /// The job's output file.
    pub output: String,
    /// The job's input limit.
    pub max_input_bytes: u64,
    /// The job's output limit.
    pub max_output_bytes: u64,
    /// The time left in the job, in milliseconds; at least 1.
    pub time_limit_ms: u64,
    /// Memory the correction may use above the service's starting size.
    pub memory_budget_bytes: u64,
    /// What to make of the photo, as [`ScanMode::code`].
    pub mode: i32,
}

/// A scanned page, saved at the destination as a one-page PDF.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ScannedPage {
    /// Bytes written to the destination.
    pub bytes: u64,
}

/// Corrects the PNG or JPEG photo at `path` through the job runner, with the
/// correction run by `engine`, and saves the page as a one-page PDF at
/// `destination`, which must not exist.
///
/// `jobs_dir` is the directory for job workspaces. Not `sync`: the call waits
/// for the service on a worker thread.
///
/// # Errors
///
/// - `InvalidInput` for an existing destination.
/// - `Unreadable` if the file cannot be read.
/// - `Refused` if it is not a PNG or JPEG image, or a limit refuses it.
/// - `TimedOut` past the job's time limit.
/// - `Cancelled` if `cancel` is cancelled.
/// - `EngineFailed` if the correction failed, crashed, or wrote a PDF that
///   did not pass the pre-check.
pub fn scan_photo(
    path: String,
    jobs_dir: String,
    destination: String,
    mode: ScanMode,
    cancel: &CancelHandle,
    engine: impl Fn(ScanServiceRequest) -> DartFnFuture<EngineOutcome>,
) -> Result<ScannedPage, BridgeError> {
    scan_with(
        &path,
        &jobs_dir,
        &destination,
        mode,
        cancel,
        JobLimits::default(),
        |request| futures_executor::block_on(engine(request)),
    )
}

fn scan_with(
    path: &str,
    jobs_dir: &str,
    destination: &str,
    mode: ScanMode,
    cancel: &CancelHandle,
    limits: JobLimits,
    engine: impl Fn(ScanServiceRequest) -> EngineOutcome,
) -> Result<ScannedPage, BridgeError> {
    image_job(
        path,
        destination,
        (jobs_dir, limits),
        mode.code(),
        &PageVerifier,
        cancel,
        engine,
    )
}

/// Runs the image service on the PNG or JPEG at `path` with `code` (a
/// `paperwarden_scan::service::ScanMode` code) and exports what it wrote to
/// `destination` once `verifier` accepts it.
pub(crate) fn image_job(
    path: &str,
    destination: &str,
    (jobs_dir, limits): (&str, JobLimits),
    code: i32,
    verifier: &dyn OutputVerifier,
    cancel: &CancelHandle,
    engine: impl Fn(ScanServiceRequest) -> EngineOutcome,
) -> Result<ScannedPage, BridgeError> {
    let processor = ServiceScan {
        engine,
        limits,
        code,
    };
    let operation = Operation {
        validator: &ImageType,
        processor: &processor,
        verifier,
    };
    let runner = JobRunner::new(jobs_dir, limits);
    let mut ready = runner
        .run(job_id("scan")?, Path::new(path), &operation, cancel.token())
        .map_err(|report| report_error(&report))?;
    let exported = ready.export_to(Path::new(destination));
    drop(ready.finish());
    let bytes = exported.map_err(job_error)?;
    Ok(ScannedPage { bytes })
}

/// The app's own check of the service's PDF: it must pass the pre-check
/// like any PDF the app opens.
struct PageVerifier;

impl OutputVerifier for PageVerifier {
    fn verify(&self, output: &Path, _len: u64) -> Result<(), Rejection> {
        let bytes = std::fs::read(output).map_err(|_| Rejection("the page cannot be read"))?;
        precheck_pdf(&bytes, &ScanLimits::default(), &mut || Ok(()))
            .map(drop)
            .map_err(|_| Rejection("the page does not pass the PDF pre-check"))
    }
}

struct ServiceScan<F> {
    engine: F,
    limits: JobLimits,
    code: i32,
}

impl<F: Fn(ScanServiceRequest) -> EngineOutcome> Processor for ServiceScan<F> {
    fn process(&self, context: &mut ProcessContext<'_>) -> Result<(), EngineError> {
        drop(context.create_output()?);
        let time_limit = context
            .remaining_time()
            .unwrap_or_else(|| self.limits.max_duration())
            .min(MAX_TIME_LIMIT);
        if time_limit.is_zero() {
            return Err(Interruption::TimedOut.into());
        }
        let (Some(input), Some(output)) = (
            context.input_path().to_str(),
            context.output_path().to_str(),
        ) else {
            return Err(EngineError::Failed(
                "the workspace path cannot be passed on",
            ));
        };
        let request = ScanServiceRequest {
            input: input.to_owned(),
            output: output.to_owned(),
            max_input_bytes: self.limits.max_input_bytes(),
            max_output_bytes: self.limits.max_output_bytes(),
            time_limit_ms: u64::try_from(time_limit.as_millis())
                .unwrap_or(u64::MAX)
                .max(1),
            memory_budget_bytes: DEFAULT_MEMORY_BUDGET,
            mode: self.code,
        };
        outcome_result((self.engine)(request))?;
        context.checkpoint()?;
        Ok(())
    }
}

fn outcome_result(outcome: EngineOutcome) -> Result<(), EngineError> {
    let status = match outcome.end {
        EngineEnd::Finished => ServiceStatus::from_code(outcome.status),
        EngineEnd::TimedOut => return Err(Interruption::TimedOut.into()),
        EngineEnd::Died => return Err(EngineError::Failed("the scan engine stopped")),
        EngineEnd::Unavailable => {
            return Err(EngineError::Failed("the scan engine could not be started"))
        }
    };
    Err(match status {
        Some(ServiceStatus::Scanned) => return Ok(()),
        Some(ServiceStatus::TimedOut) => Interruption::TimedOut.into(),
        Some(ServiceStatus::OutputTooLarge) => EngineError::OutputLimit,
        Some(ServiceStatus::InputTooLarge) => EngineError::LimitExceeded("the photo is too large"),
        Some(ServiceStatus::OpenFailed) => EngineError::Failed("the photo could not be decoded"),
        Some(
            ServiceStatus::InvalidRequest
            | ServiceStatus::AlreadyUsed
            | ServiceStatus::Unconfined
            | ServiceStatus::LibraryUnavailable
            | ServiceStatus::Unreadable
            | ServiceStatus::WriteFailed,
        ) => EngineError::Failed("the scan engine could not run"),
        // Render, transform and OCR answers are never valid for a scan.
        Some(
            ServiceStatus::Rendered
            | ServiceStatus::TooManyPages
            | ServiceStatus::NoPages
            | ServiceStatus::OutsideDocument
            | ServiceStatus::PageFailed
            | ServiceStatus::Transformed
            | ServiceStatus::TransformedRepaired
            | ServiceStatus::NotVerified
            | ServiceStatus::TransformFailed
            | ServiceStatus::Recognized
            | ServiceStatus::Searched,
        )
        | None => EngineError::Failed("the scan engine gave an unknown answer"),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::probe::BridgeErrorKind;
    use crate::api::render::NEXT_JOB;
    use paperwarden_scan::pdf::write_page_pdf;
    use paperwarden_scan::Gray;
    use std::cell::RefCell;
    use std::fs;
    use std::path::PathBuf;
    use std::sync::atomic::Ordering;
    use std::time::Duration;

    struct Dirs {
        root: PathBuf,
    }

    impl Dirs {
        fn new(name: &str) -> Self {
            let root = std::env::temp_dir().join(format!(
                "pw-scan-{name}-{}-{}",
                std::process::id(),
                NEXT_JOB.fetch_add(1, Ordering::Relaxed)
            ));
            let _ = fs::remove_dir_all(&root);
            fs::create_dir_all(&root).unwrap();
            Self { root }
        }

        fn jobs(&self) -> String {
            self.root.join("jobs").to_string_lossy().into_owned()
        }

        fn path(&self, name: &str) -> String {
            self.root.join(name).to_string_lossy().into_owned()
        }

        fn file(&self, name: &str, bytes: &[u8]) -> String {
            let path = self.path(name);
            fs::write(&path, bytes).unwrap();
            path
        }

        fn assert_no_workspace(&self) {
            let left: Vec<_> = fs::read_dir(self.root.join("jobs"))
                .map(|entries| entries.filter_map(Result::ok).map(|e| e.path()).collect())
                .unwrap_or_default();
            assert!(left.is_empty(), "workspaces left behind: {left:?}");
        }
    }

    impl Drop for Dirs {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.root);
        }
    }

    /// Only the signature matters here: the photo is decoded in the service.
    const JPEG_FILE: &[u8] = b"\xff\xd8\xff\xe0\0\x10JFIF\0";

    fn limits() -> JobLimits {
        JobLimits::new(64 << 20, 64 << 20, Duration::from_secs(30)).unwrap()
    }

    fn finished(status: ServiceStatus) -> EngineOutcome {
        EngineOutcome {
            end: EngineEnd::Finished,
            status: status.code(),
        }
    }

    fn page_pdf() -> Vec<u8> {
        let pixels = (0..200 * 300)
            .map(|i| if (i / 200) % 9 == 0 { 30 } else { 255 })
            .collect();
        let mut pdf = Vec::new();
        write_page_pdf(&Gray::new(200, 300, pixels).unwrap(), &mut pdf).unwrap();
        pdf
    }

    fn writing(bytes: Vec<u8>) -> impl Fn(ScanServiceRequest) -> EngineOutcome {
        move |request| {
            fs::write(&request.output, &bytes).unwrap();
            finished(ServiceStatus::Scanned)
        }
    }

    fn scan(
        dirs: &Dirs,
        input: &str,
        destination: &str,
        engine: impl Fn(ScanServiceRequest) -> EngineOutcome,
    ) -> Result<ScannedPage, BridgeError> {
        scan_with(
            input,
            &dirs.jobs(),
            destination,
            ScanMode::Correct,
            &CancelHandle::new(),
            limits(),
            engine,
        )
    }

    #[test]
    fn the_service_gets_the_staged_copy_and_its_page_is_saved() {
        let dirs = Dirs::new("saved");
        let input = dirs.file("photo.jpg", JPEG_FILE);
        let destination = dirs.path("page.pdf");
        let pdf = page_pdf();
        let seen = RefCell::new(None);
        let result = scan(&dirs, &input, &destination, |request| {
            assert_ne!(request.input, input, "the original is never passed on");
            assert_eq!(fs::read(&request.input).unwrap(), JPEG_FILE);
            assert_eq!(fs::metadata(&request.output).unwrap().len(), 0);
            assert!(request.time_limit_ms >= 1);
            *seen.borrow_mut() = Some(request.clone());
            writing(pdf.clone())(request)
        })
        .unwrap();
        assert_eq!(result.bytes, pdf.len() as u64);
        assert_eq!(fs::read(&destination).unwrap(), pdf);
        assert!(seen.borrow().is_some());
        dirs.assert_no_workspace();
    }

    #[test]
    fn a_file_that_is_not_an_image_never_reaches_the_service() {
        let dirs = Dirs::new("refused");
        for bytes in [&b"%PDF-1.7\n"[..], b"GIF89a....", b""] {
            let input = dirs.file("not-an-image", bytes);
            let error = scan(&dirs, &input, &dirs.path("page.pdf"), |_| {
                panic!("the service ran")
            })
            .unwrap_err();
            assert_eq!(error.kind, BridgeErrorKind::Refused, "{bytes:?}");
            dirs.assert_no_workspace();
        }
    }

    #[test]
    fn a_page_that_fails_the_pre_check_is_never_saved() {
        let dirs = Dirs::new("unverified");
        let input = dirs.file("photo.jpg", JPEG_FILE);
        let destination = dirs.path("page.pdf");
        for bytes in [
            b"%PDF-1.4\ngarbage".to_vec(),
            b"not a pdf".to_vec(),
            Vec::new(),
        ] {
            let error = scan(&dirs, &input, &destination, writing(bytes)).unwrap_err();
            assert_eq!(error.kind, BridgeErrorKind::EngineFailed);
            assert!(!Path::new(&destination).exists());
            dirs.assert_no_workspace();
        }
    }

    #[test]
    fn failures_and_unexpected_answers_are_engine_failures() {
        let dirs = Dirs::new("failed");
        let input = dirs.file("photo.jpg", JPEG_FILE);
        let destination = dirs.path("page.pdf");
        for status in [
            ServiceStatus::OpenFailed,
            ServiceStatus::Recognized,
            ServiceStatus::Transformed,
            ServiceStatus::Rendered,
            ServiceStatus::LibraryUnavailable,
        ] {
            let error = scan(&dirs, &input, &destination, |request| {
                fs::write(&request.output, page_pdf()).unwrap();
                finished(status)
            })
            .unwrap_err();
            assert_eq!(error.kind, BridgeErrorKind::EngineFailed, "{status:?}");
            assert!(!Path::new(&destination).exists(), "{status:?}");
        }
        for (end, kind) in [
            (EngineEnd::Died, BridgeErrorKind::EngineFailed),
            (EngineEnd::Unavailable, BridgeErrorKind::EngineFailed),
            (EngineEnd::TimedOut, BridgeErrorKind::TimedOut),
        ] {
            let error = scan(&dirs, &input, &destination, |_| EngineOutcome {
                end,
                status: 0,
            })
            .unwrap_err();
            assert_eq!(error.kind, kind, "{end:?}");
        }
        dirs.assert_no_workspace();
    }

    #[test]
    fn an_existing_destination_is_never_overwritten() {
        let dirs = Dirs::new("exists");
        let input = dirs.file("photo.jpg", JPEG_FILE);
        let destination = dirs.file("page.pdf", b"mine");
        assert!(scan(&dirs, &input, &destination, writing(page_pdf())).is_err());
        assert_eq!(fs::read(&destination).unwrap(), b"mine");
        dirs.assert_no_workspace();
    }

    #[test]
    fn each_mode_reaches_the_service_as_the_code_it_reads() {
        use paperwarden_scan::pdf::Layout;
        use paperwarden_scan::service::ScanMode as Service;
        for (mode, service) in [
            (ScanMode::Correct, Service::Correct),
            (ScanMode::FitImage, Service::Keep(Layout::Fit)),
            (ScanMode::A4, Service::Keep(Layout::A4)),
            (ScanMode::Letter, Service::Keep(Layout::LETTER)),
        ] {
            assert_eq!(Service::from_code(mode.code()), Some(service), "{mode:?}");
        }

        let dirs = Dirs::new("mode");
        let input = dirs.file("photo.jpg", JPEG_FILE);
        let destination = dirs.path("page.pdf");
        let seen = RefCell::new(None);
        scan_with(
            &input,
            &dirs.jobs(),
            &destination,
            ScanMode::Letter,
            &CancelHandle::new(),
            limits(),
            |request| {
                *seen.borrow_mut() = Some(request.mode);
                writing(page_pdf())(request)
            },
        )
        .unwrap();
        assert_eq!(*seen.borrow(), Some(3));
        dirs.assert_no_workspace();
    }
}
