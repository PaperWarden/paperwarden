//! Recognising the text in a photo or scan with Tesseract in another process
//! (#116, PW-015).
//!
//! As for rendering, the job runs here, in the app process: the image is
//! staged into an isolated workspace and its type is checked; only the
//! recognition leaves the process. The processor hands the staged copy and
//! the empty output to `engine`, a Dart callback that passes them to the
//! platform's isolated service with the bundled model, and waits for its
//! answer. The answer is parsed and checked here before any text reaches
//! the app.

use std::cell::RefCell;
use std::fs::File;
use std::io::Read;
use std::path::Path;

use flutter_rust_bridge::DartFnFuture;
use paperwarden_core::engine::OutputVerifier;
use paperwarden_core::engine::{EngineError, Interruption, ProcessContext, Processor};
use paperwarden_core::validation::{InputValidator, Rejection, StagedInput};
use paperwarden_core::{JobLimits, JobRunner, Operation};
use paperwarden_ocr::service::{split_recognized, MAX_TEXT_BYTES};
use paperwarden_service::{ServiceStatus, DEFAULT_MEMORY_BUDGET, MAX_TIME_LIMIT};

use super::probe::{BridgeError, BridgeErrorKind, CancelHandle};
use super::render::{job_id, report_error, EngineEnd, EngineOutcome};

/// What the OCR service is asked to do. Paths are inside the job's
/// workspace: the staged copy, never the original, and an output file that
/// already exists and is empty. The platform supplies the model.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct OcrServiceRequest {
    /// The staged copy of the image.
    pub input: String,
    /// The job's output file.
    pub output: String,
    /// The job's input limit.
    pub max_input_bytes: u64,
    /// The job's output limit.
    pub max_output_bytes: u64,
    /// The time left in the job, in milliseconds; at least 1.
    pub time_limit_ms: u64,
    /// Memory Tesseract may use above the service's starting size.
    pub memory_budget_bytes: u64,
}

/// The text recognised in an image.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct RecognizedText {
    /// The text, lines separated by newlines; empty if none was found.
    pub text: String,
    /// Tesseract's mean word confidence, 0 to 100.
    pub confidence: i32,
}

/// Recognises the printed text in the PNG or JPEG image at `path` through
/// the job runner, with Tesseract run by `engine`.
///
/// `jobs_dir` is the directory for job workspaces. Not `sync`: the call waits
/// for the service on a worker thread.
///
/// # Errors
///
/// - [`BridgeErrorKind::Unreadable`] if the file cannot be read.
/// - [`BridgeErrorKind::Refused`] if it is not a PNG or JPEG image, or a
///   limit refuses it.
/// - [`BridgeErrorKind::TimedOut`] past the job's time limit.
/// - [`BridgeErrorKind::Cancelled`] if `cancel` is cancelled.
/// - [`BridgeErrorKind::EngineFailed`] if recognition failed, crashed, or
///   gave an answer that did not verify.
///
/// [`BridgeErrorKind::Unreadable`]: super::probe::BridgeErrorKind::Unreadable
/// [`BridgeErrorKind::Refused`]: super::probe::BridgeErrorKind::Refused
/// [`BridgeErrorKind::TimedOut`]: super::probe::BridgeErrorKind::TimedOut
/// [`BridgeErrorKind::Cancelled`]: super::probe::BridgeErrorKind::Cancelled
/// [`BridgeErrorKind::EngineFailed`]: super::probe::BridgeErrorKind::EngineFailed
pub fn recognize_image(
    path: String,
    jobs_dir: String,
    cancel: &CancelHandle,
    engine: impl Fn(OcrServiceRequest) -> DartFnFuture<EngineOutcome>,
) -> Result<RecognizedText, BridgeError> {
    recognize_with(&path, &jobs_dir, cancel, JobLimits::default(), |request| {
        futures_executor::block_on(engine(request))
    })
}

fn recognize_with(
    path: &str,
    jobs_dir: &str,
    cancel: &CancelHandle,
    limits: JobLimits,
    engine: impl Fn(OcrServiceRequest) -> EngineOutcome,
) -> Result<RecognizedText, BridgeError> {
    let processor = ServiceOcr {
        engine,
        limits,
        answer: RefCell::new(None),
    };
    let operation = Operation {
        validator: &ImageType,
        processor: &processor,
        verifier: &TextVerifier,
    };
    let runner = JobRunner::new(jobs_dir, limits);
    let ready = runner
        .run(job_id("ocr")?, Path::new(path), &operation, cancel.token())
        .map_err(|report| report_error(&report))?;
    // Nothing is exported: the text goes to the app, not to a file.
    drop(ready.finish());
    processor.answer.into_inner().ok_or_else(|| BridgeError {
        kind: BridgeErrorKind::EngineFailed,
        message: "the OCR engine gave no answer".to_owned(),
    })
}

const PNG: &[u8] = &[0x89, b'P', b'N', b'G', 0x0d, 0x0a, 0x1a, 0x0a];
const JPEG: &[u8] = &[0xff, 0xd8, 0xff];

/// Accepts PNG and JPEG images, the formats decoded in Rust in the service.
pub(crate) struct ImageType;

impl InputValidator for ImageType {
    fn validate(&self, input: &StagedInput<'_>) -> Result<(), Rejection> {
        let header = input.header();
        if header.starts_with(PNG) || header.starts_with(JPEG) {
            Ok(())
        } else {
            Err(Rejection("the file is not a PNG or JPEG image"))
        }
    }
}

/// Accepts the recognised text the processor left as the output: UTF-8,
/// within the service's text limit.
struct TextVerifier;

impl OutputVerifier for TextVerifier {
    fn verify(&self, output: &Path, len: u64) -> Result<(), Rejection> {
        let limit = u64::try_from(MAX_TEXT_BYTES).unwrap_or(u64::MAX);
        if len > limit {
            return Err(Rejection("the text is too long"));
        }
        let text = std::fs::read(output).map_err(|_| Rejection("the text cannot be read"))?;
        if std::str::from_utf8(&text).is_err() {
            return Err(Rejection("the text is not UTF-8"));
        }
        Ok(())
    }
}

struct ServiceOcr<F> {
    engine: F,
    limits: JobLimits,
    answer: RefCell<Option<RecognizedText>>,
}

impl<F: Fn(OcrServiceRequest) -> EngineOutcome> Processor for ServiceOcr<F> {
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
        let request = OcrServiceRequest {
            input: input.to_owned(),
            output: output.to_owned(),
            max_input_bytes: self.limits.max_input_bytes(),
            max_output_bytes: self.limits.max_output_bytes(),
            time_limit_ms: u64::try_from(time_limit.as_millis())
                .unwrap_or(u64::MAX)
                .max(1),
            memory_budget_bytes: DEFAULT_MEMORY_BUDGET,
        };
        outcome_result((self.engine)(request))?;
        context.checkpoint()?;

        let mut answer = Vec::new();
        File::open(context.output_path())?
            .take(self.limits.max_output_bytes())
            .read_to_end(&mut answer)?;
        let recognized = split_recognized(&answer).ok_or(EngineError::Failed(
            "the OCR engine gave a malformed answer",
        ))?;
        // Only the text stays as the job's output, for the verifier.
        std::fs::write(context.output_path(), recognized.text)?;
        *self.answer.borrow_mut() = Some(RecognizedText {
            text: recognized.text.to_owned(),
            confidence: recognized.confidence,
        });
        Ok(())
    }
}

fn outcome_result(outcome: EngineOutcome) -> Result<(), EngineError> {
    let status = match outcome.end {
        EngineEnd::Finished => ServiceStatus::from_code(outcome.status),
        EngineEnd::TimedOut => return Err(Interruption::TimedOut.into()),
        EngineEnd::Died => return Err(EngineError::Failed("the OCR engine stopped")),
        EngineEnd::Unavailable => {
            return Err(EngineError::Failed("the OCR engine could not be started"))
        }
    };
    Err(match status {
        Some(ServiceStatus::Recognized) => return Ok(()),
        Some(ServiceStatus::TimedOut) => Interruption::TimedOut.into(),
        Some(ServiceStatus::OutputTooLarge) => EngineError::OutputLimit,
        Some(ServiceStatus::InputTooLarge) => EngineError::LimitExceeded("the image is too large"),
        Some(ServiceStatus::OpenFailed) => EngineError::Failed("the image could not be decoded"),
        Some(ServiceStatus::PageFailed) => EngineError::Failed("the text could not be recognised"),
        Some(
            ServiceStatus::InvalidRequest
            | ServiceStatus::AlreadyUsed
            | ServiceStatus::Unconfined
            | ServiceStatus::LibraryUnavailable
            | ServiceStatus::Unreadable
            | ServiceStatus::WriteFailed,
        ) => EngineError::Failed("the OCR engine could not run"),
        // Render, transform and scan answers are never valid for recognition.
        Some(
            ServiceStatus::Rendered
            | ServiceStatus::TooManyPages
            | ServiceStatus::NoPages
            | ServiceStatus::OutsideDocument
            | ServiceStatus::Transformed
            | ServiceStatus::TransformedRepaired
            | ServiceStatus::NotVerified
            | ServiceStatus::TransformFailed
            | ServiceStatus::Scanned
            | ServiceStatus::Searched,
        )
        | None => EngineError::Failed("the OCR engine gave an unknown answer"),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::probe::BridgeErrorKind;
    use crate::api::render::NEXT_JOB;
    use paperwarden_ocr::service::write_recognized;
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
                "pw-ocr-{name}-{}-{}",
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

        fn file(&self, name: &str, bytes: &[u8]) -> String {
            let path = self.root.join(name);
            fs::write(&path, bytes).unwrap();
            path.to_string_lossy().into_owned()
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

    /// Only the signature matters here: the image is decoded in the service.
    const PNG_FILE: &[u8] = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR";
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

    fn answering(text: &str, confidence: i32) -> impl Fn(OcrServiceRequest) -> EngineOutcome + '_ {
        move |request| {
            let mut answer = Vec::new();
            write_recognized(&mut answer, confidence, text).unwrap();
            fs::write(&request.output, answer).unwrap();
            finished(ServiceStatus::Recognized)
        }
    }

    fn recognize(
        dirs: &Dirs,
        input: &str,
        engine: impl Fn(OcrServiceRequest) -> EngineOutcome,
    ) -> Result<RecognizedText, BridgeError> {
        recognize_with(input, &dirs.jobs(), &CancelHandle::new(), limits(), engine)
    }

    #[test]
    fn the_service_gets_the_staged_copy_and_its_text_is_returned() {
        let dirs = Dirs::new("text");
        for (name, bytes) in [("photo.png", PNG_FILE), ("photo.jpg", JPEG_FILE)] {
            let input = dirs.file(name, bytes);
            let seen = RefCell::new(None);
            let result = recognize(&dirs, &input, |request| {
                assert_ne!(request.input, input, "the original is never passed on");
                assert_eq!(fs::read(&request.input).unwrap(), bytes);
                assert_eq!(fs::metadata(&request.output).unwrap().len(), 0);
                assert!(request.time_limit_ms >= 1);
                *seen.borrow_mut() = Some(request.clone());
                answering("Hello\nworld", 91)(request)
            })
            .unwrap();
            assert_eq!(
                result,
                RecognizedText {
                    text: "Hello\nworld".to_owned(),
                    confidence: 91,
                }
            );
            assert!(seen.borrow().is_some());
            dirs.assert_no_workspace();
        }
    }

    #[test]
    fn an_image_with_no_text_gives_empty_text() {
        let dirs = Dirs::new("empty");
        let input = dirs.file("blank.png", PNG_FILE);
        let result = recognize(&dirs, &input, answering("", 0)).unwrap();
        assert_eq!(result.text, "");
    }

    #[test]
    fn a_file_that_is_not_an_image_never_reaches_the_service() {
        let dirs = Dirs::new("refused");
        for bytes in [&b"%PDF-1.7\n"[..], b"GIF89a....", b""] {
            let input = dirs.file("not-an-image", bytes);
            let error = recognize(&dirs, &input, |_| panic!("the service ran")).unwrap_err();
            assert_eq!(error.kind, BridgeErrorKind::Refused, "{bytes:?}");
            dirs.assert_no_workspace();
        }
    }

    #[test]
    fn a_malformed_or_unexpected_answer_is_an_engine_failure() {
        let dirs = Dirs::new("malformed");
        let input = dirs.file("photo.png", PNG_FILE);
        let garbage = |request: OcrServiceRequest| {
            fs::write(&request.output, b"PWT1 not really").unwrap();
            finished(ServiceStatus::Recognized)
        };
        let error = recognize(&dirs, &input, garbage).unwrap_err();
        assert_eq!(error.kind, BridgeErrorKind::EngineFailed);
        for status in [
            ServiceStatus::Rendered,
            ServiceStatus::Transformed,
            ServiceStatus::PageFailed,
            ServiceStatus::OpenFailed,
            ServiceStatus::LibraryUnavailable,
        ] {
            let error = recognize(&dirs, &input, |_| finished(status)).unwrap_err();
            assert_eq!(error.kind, BridgeErrorKind::EngineFailed, "{status:?}");
        }
        dirs.assert_no_workspace();
    }

    #[test]
    fn a_service_that_dies_or_times_out_is_a_typed_error() {
        let dirs = Dirs::new("ended");
        let input = dirs.file("photo.png", PNG_FILE);
        let ended = |end| move |_| EngineOutcome { end, status: -1 };
        let died = recognize(&dirs, &input, ended(EngineEnd::Died)).unwrap_err();
        assert_eq!(died.kind, BridgeErrorKind::EngineFailed);
        let late = recognize(&dirs, &input, ended(EngineEnd::TimedOut)).unwrap_err();
        assert_eq!(late.kind, BridgeErrorKind::TimedOut);
        let late = recognize(&dirs, &input, |_| finished(ServiceStatus::TimedOut)).unwrap_err();
        assert_eq!(late.kind, BridgeErrorKind::TimedOut);
        let big = recognize(&dirs, &input, |_| finished(ServiceStatus::InputTooLarge)).unwrap_err();
        assert_eq!(big.kind, BridgeErrorKind::Refused);
        dirs.assert_no_workspace();
    }
}
