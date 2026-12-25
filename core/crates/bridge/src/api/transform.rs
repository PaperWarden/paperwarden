//! PDF structure transforms with qpdf in another process (#80, ADR-0008).
//!
//! As for rendering (#59), the job runs here, in the app process: the input
//! is staged into an isolated workspace, validated and pre-checked, and the
//! output verified before export. Only the qpdf step leaves the process: the
//! processor hands the staged copy, the empty output and the encoded
//! transform to `engine`, a Dart callback that passes them to the platform's
//! isolated service. On Android that is `RenderService`'s
//! `android:isolatedProcess`, where qpdf transforms the document in memory
//! and checks the result's page count before writing it.
//!
//! The app process never calls qpdf: it only encodes the transform. Its own
//! checks are PaperWarden's pre-check, before the job (except for Decrypt,
//! whose input cannot be measured without the password) and on every
//! unencrypted result.

use std::fs::File;
use std::io::Read;
use std::path::Path;

use flutter_rust_bridge::DartFnFuture;
use paperwarden_core::engine::{
    EngineError, Interruption, OutputVerifier, ProcessContext, Processor,
};
use paperwarden_core::validation::{MagicBytes, Rejection};
use paperwarden_core::{JobLimits, JobRunner, Notice, Operation};
use paperwarden_pdf::precheck;
use paperwarden_pdf_scan::{scan, ScanLimits};
use paperwarden_qpdf::form::Answer;
use paperwarden_qpdf::{
    Clean, CompressLevel, Ink, PageRange, Placement, Redaction, Rotation, Signature, Transform,
};
use paperwarden_service::{ServiceStatus, DEFAULT_MEMORY_BUDGET, MAX_TIME_LIMIT};

use super::document::{document_notice, DocumentNotice};
use super::probe::{BridgeError, CancelHandle};
use super::render::{job_error, job_id, report_error, EngineEnd, EngineOutcome};

/// Which structural transform to run.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum PdfTransformKind {
    /// Read and write the document again, repairing what qpdf can.
    Rewrite,
    /// Rotate pages clockwise.
    Rotate,
    /// Keep only some pages.
    Extract,
    /// Encrypt with AES-256.
    Encrypt,
    /// Remove encryption.
    Decrypt,
    /// Make the document smaller (#118).
    Compress,
    /// Remove hidden data and active content (roadmap phase 7).
    Sanitize,
    /// Reorder, repeat or leave out pages (#123).
    Arrange,
    /// Draw a signature on a page (roadmap phase 10).
    Sign,
    /// Redact areas of pages for good (roadmap phase 9).
    Redact,
    /// Fill in form fields: `answers`.
    FillForm,
}

/// The colour of a drawn signature.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub enum PdfInk {
    /// Black.
    #[default]
    Black,
    /// Dark blue.
    Blue,
}

/// A drawn signature and where it goes, for [`PdfTransformKind::Sign`].
/// Positions are fractions in units of 1/65535: the placement of the page as
/// shown, the points of the placement, both from the top-left corner.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct PdfSignature {
    /// The page, from 1.
    pub page: u32,
    /// The placement's left edge.
    pub x: u16,
    /// The placement's top edge.
    pub y: u16,
    /// The placement's width.
    pub width: u16,
    /// The placement's height.
    pub height: u16,
    /// The colour.
    pub ink: PdfInk,
    /// How many points each stroke has.
    pub stroke_lengths: Vec<u16>,
    /// Every stroke's points, in order, as x then y.
    pub points: Vec<u16>,
}

impl PdfSignature {
    fn to_signature(&self) -> Result<Signature, BridgeError> {
        let total: usize = self.stroke_lengths.iter().map(|&n| usize::from(n)).sum();
        if total.checked_mul(2) != Some(self.points.len()) {
            return Err(BridgeError::invalid_input(
                "the signature's points don't match its strokes",
            ));
        }
        let mut pairs = self.points.as_chunks::<2>().0.iter().map(|&[x, y]| (x, y));
        let strokes = self
            .stroke_lengths
            .iter()
            .map(|&n| pairs.by_ref().take(usize::from(n)).collect())
            .collect();
        Ok(Signature {
            page: self.page,
            place: Placement {
                x: self.x,
                y: self.y,
                width: self.width,
                height: self.height,
            },
            ink: match self.ink {
                PdfInk::Black => Ink::Black,
                PdfInk::Blue => Ink::Blue,
            },
            strokes,
        })
    }
}

/// The boxes to redact, for [`PdfTransformKind::Redact`]: for each box, its
/// page (from 1) in `pages` and four numbers in `areas` (left, top, width,
/// height, as fractions of the page as shown in units of 1/65535, from the
/// top-left corner).
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct PdfRedaction {
    /// Each box's page.
    pub pages: Vec<u32>,
    /// Each box's left, top, width and height, in order.
    pub areas: Vec<u16>,
}

impl PdfRedaction {
    fn to_marks(&self) -> Result<Vec<Redaction>, BridgeError> {
        let (areas, rest) = self.areas.as_chunks::<4>();
        if !rest.is_empty() || areas.len() != self.pages.len() {
            return Err(BridgeError::invalid_input(
                "the redaction boxes don't match their pages",
            ));
        }
        Ok(self
            .pages
            .iter()
            .zip(areas)
            .map(|(&page, &[x, y, width, height])| Redaction {
                page,
                area: Placement {
                    x,
                    y,
                    width,
                    height,
                },
            })
            .collect())
    }
}

/// What [`PdfTransformKind::Sanitize`] removes. Earlier saved versions
/// always go.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct PdfClean {
    /// Properties, XMP metadata, thumbnails and application data.
    pub metadata: bool,
    /// Scripts, actions that run on their own, media and XFA forms.
    pub active: bool,
    /// Embedded files and file attachments.
    pub attachments: bool,
    /// Links to web addresses.
    pub links: bool,
    /// Comments and markups.
    pub comments: bool,
}

/// How hard [`PdfTransformKind::Compress`] works on images.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum PdfCompressLevel {
    /// Images at most 150 pixels per inch, JPEG quality 75.
    Balanced,
    /// Images at most 100 pixels per inch, JPEG quality 55.
    Smallest,
}

/// A structural transform of one PDF.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct PdfTransform {
    /// Which transform.
    pub kind: PdfTransformKind,
    /// For [`PdfTransformKind::Rotate`]: quarter turns clockwise, 1 to 3.
    pub quarter_turns: u8,
    /// For Rotate and Extract: the first page, from 1.
    pub first_page: u32,
    /// For Rotate and Extract: the last page; `None` for the last one.
    pub last_page: Option<u32>,
    /// For Encrypt, the password that opens the result (may be empty); for
    /// Decrypt, the password that opens the input.
    pub password: String,
    /// For Encrypt: the owner password, which must not be empty.
    pub owner_password: String,
    /// For Compress: how hard.
    pub compress_level: PdfCompressLevel,
    /// For Sanitize: what to remove.
    pub clean: PdfClean,
    /// For Arrange: the source page (from 1) of each page of the result.
    pub order: Vec<u32>,
    /// For Sign: the signature.
    pub signature: Option<PdfSignature>,
    /// For Redact: the boxes.
    pub redaction: Option<PdfRedaction>,
    /// For FillForm: a value for each field to change.
    pub answers: Option<Vec<FormAnswer>>,
}

/// A form field's new value (roadmap phase 10).
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct FormAnswer {
    /// The field's number, as `read_form` gave it.
    pub field: u32,
    /// Text, the chosen option, or `"1"` for a check that is on; empty for
    /// none.
    pub value: String,
}

impl PdfTransform {
    fn to_transform(&self) -> Result<Transform, BridgeError> {
        let pages = || PageRange {
            first: self.first_page,
            last: self.last_page,
        };
        Ok(match self.kind {
            PdfTransformKind::Rewrite => Transform::Rewrite,
            PdfTransformKind::Rotate => Transform::Rotate {
                rotation: match self.quarter_turns {
                    1 => Rotation::Quarter,
                    2 => Rotation::Half,
                    3 => Rotation::ThreeQuarters,
                    _ => return Err(BridgeError::invalid_input("rotate by 1 to 3 quarter turns")),
                },
                pages: pages(),
            },
            PdfTransformKind::Extract => Transform::Extract { pages: pages() },
            PdfTransformKind::Encrypt => Transform::Encrypt {
                user: self.password.clone(),
                owner: self.owner_password.clone(),
            },
            PdfTransformKind::Decrypt => Transform::Decrypt {
                password: self.password.clone(),
            },
            PdfTransformKind::Compress => Transform::Compress {
                level: match self.compress_level {
                    PdfCompressLevel::Balanced => CompressLevel::Balanced,
                    PdfCompressLevel::Smallest => CompressLevel::Smallest,
                },
            },
            PdfTransformKind::Sign => Transform::Sign {
                signature: self
                    .signature
                    .as_ref()
                    .ok_or_else(|| BridgeError::invalid_input("there is no signature"))?
                    .to_signature()?,
            },
            PdfTransformKind::Redact => Transform::Redact {
                marks: self
                    .redaction
                    .as_ref()
                    .ok_or_else(|| BridgeError::invalid_input("there is nothing to redact"))?
                    .to_marks()?,
            },
            PdfTransformKind::FillForm => Transform::FillForm {
                answers: self
                    .answers
                    .iter()
                    .flatten()
                    .map(|answer| Answer {
                        field: answer.field,
                        value: answer.value.clone(),
                    })
                    .collect(),
            },
            PdfTransformKind::Arrange => Transform::Arrange {
                order: self.order.clone(),
            },
            PdfTransformKind::Sanitize => Transform::Sanitize {
                clean: Clean {
                    metadata: self.clean.metadata,
                    active: self.clean.active,
                    attachments: self.clean.attachments,
                    links: self.clean.links,
                    comments: self.clean.comments,
                },
            },
        })
    }
}

/// What the service is asked to do. Paths are inside the job's workspace:
/// the staged copy, never the original, and an output file that already
/// exists and is empty.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct TransformRequest {
    /// The staged copy of the input.
    pub input: String,
    /// The job's output file.
    pub output: String,
    /// The encoded transform. It can hold passwords: pass it on in memory
    /// only.
    pub transform: Vec<u8>,
    /// The job's input limit.
    pub max_input_bytes: u64,
    /// The job's output limit.
    pub max_output_bytes: u64,
    /// The time left in the job, in milliseconds; at least 1.
    pub time_limit_ms: u64,
    /// Memory qpdf may use above the service's starting size.
    pub memory_budget_bytes: u64,
}

/// A transformed PDF, saved at the destination.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct TransformedPdf {
    /// Bytes written to the destination.
    pub bytes: u64,
    /// What the user must be told about the document.
    pub notices: Vec<DocumentNotice>,
}

/// Runs `transform` on the PDF at `path` through the job runner, with qpdf
/// run by `engine`, and saves the result at `destination`, which must not
/// exist.
///
/// `jobs_dir` is the directory for job workspaces. Not `sync`: the call waits
/// for the service on a worker thread.
///
/// # Errors
///
/// - [`BridgeErrorKind::InvalidInput`](super::probe::BridgeErrorKind) for a
///   transform that cannot be run or an existing destination.
/// - `Unreadable` if the file cannot be read.
/// - `Refused` if the pre-check or a limit refuses it.
/// - `TimedOut` past the job's time limit.
/// - `Cancelled` if `cancel` is cancelled.
/// - `EngineFailed` if qpdf failed (a wrong password included), crashed, or
///   produced a result that did not verify.
pub fn transform_pdf(
    path: String,
    jobs_dir: String,
    destination: String,
    transform: PdfTransform,
    cancel: &CancelHandle,
    engine: impl Fn(TransformRequest) -> DartFnFuture<EngineOutcome>,
) -> Result<TransformedPdf, BridgeError> {
    transform_with(
        &path,
        &jobs_dir,
        &destination,
        &transform,
        cancel,
        JobLimits::default(),
        |request| futures_executor::block_on(engine(request)),
    )
}

fn transform_with(
    path: &str,
    jobs_dir: &str,
    destination: &str,
    transform: &PdfTransform,
    cancel: &CancelHandle,
    limits: JobLimits,
    engine: impl Fn(TransformRequest) -> EngineOutcome,
) -> Result<TransformedPdf, BridgeError> {
    let transform = transform.to_transform()?;
    // Arguments the service would refuse are refused here, before staging.
    let encoded = Encoded(
        transform
            .encode()
            .map_err(|error| BridgeError::invalid_input(error.to_string()))?,
    );
    let processor = ServiceTransform {
        engine,
        transform: &transform,
        encoded: &encoded,
        limits,
    };
    let verifier = TransformVerifier {
        encrypted: matches!(transform, Transform::Encrypt { .. }),
    };
    let validator = MagicBytes::new(0, b"%PDF-");
    let operation = Operation {
        validator: &validator,
        processor: &processor,
        verifier: &verifier,
    };
    let runner = JobRunner::new(jobs_dir, limits);
    let mut ready = runner
        .run(
            job_id("transform")?,
            Path::new(path),
            &operation,
            cancel.token(),
        )
        .map_err(|report| report_error(&report))?;
    let exported = ready.export_to(Path::new(destination));
    let report = ready.finish();
    let bytes = exported.map_err(job_error)?;
    Ok(TransformedPdf {
        bytes,
        notices: report.notices.into_iter().map(document_notice).collect(),
    })
}

/// The encoded transform, cleared on drop: it can hold passwords.
pub(super) struct Encoded(pub(super) Vec<u8>);

impl Drop for Encoded {
    fn drop(&mut self) {
        self.0.fill(0);
        std::hint::black_box(&self.0);
    }
}

/// What the service is asked to do for a merge (#84). Paths are inside the
/// job's workspace: the staged copies, in order, never the originals, and an
/// output file that already exists and is empty.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct MergeRequest {
    /// The staged copies of the inputs, in the order to merge them.
    pub inputs: Vec<String>,
    /// The job's output file.
    pub output: String,
    /// The encoded transform: a merge of the inputs.
    pub transform: Vec<u8>,
    /// The job's input limit, shared by every input.
    pub max_input_bytes: u64,
    /// The job's output limit.
    pub max_output_bytes: u64,
    /// The time left in the job, in milliseconds; at least 1.
    pub time_limit_ms: u64,
    /// Memory qpdf may use above the service's starting size.
    pub memory_budget_bytes: u64,
}

/// Merges the PDFs at `paths`, in order, through the job runner, with qpdf
/// run by `engine`, and saves the result at `destination`, which must not
/// exist (#84). Every input is staged, validated by content and pre-checked
/// in this process; only the merge leaves it. The result must pass the
/// pre-check too.
///
/// # Errors
///
/// As [`transform_pdf`]; also `InvalidInput` for fewer than two paths or
/// more than one job takes.
pub fn merge_pdfs(
    paths: Vec<String>,
    jobs_dir: String,
    destination: String,
    cancel: &CancelHandle,
    engine: impl Fn(MergeRequest) -> DartFnFuture<EngineOutcome>,
) -> Result<TransformedPdf, BridgeError> {
    merge_with(
        &paths,
        &jobs_dir,
        &destination,
        cancel,
        JobLimits::default(),
        |request| futures_executor::block_on(engine(request)),
    )
}

fn merge_with(
    paths: &[String],
    jobs_dir: &str,
    destination: &str,
    cancel: &CancelHandle,
    limits: JobLimits,
    engine: impl Fn(MergeRequest) -> EngineOutcome,
) -> Result<TransformedPdf, BridgeError> {
    if paths.len() < 2 {
        return Err(BridgeError::invalid_input(
            "merging needs at least two PDFs",
        ));
    }
    let encoded = Encoded(
        Transform::Merge { others: Vec::new() }
            .encode()
            .map_err(|error| BridgeError::invalid_input(error.to_string()))?,
    );
    let processor = ServiceMerge {
        engine,
        encoded: &encoded,
        limits,
    };
    let verifier = TransformVerifier { encrypted: false };
    let validator = MagicBytes::new(0, b"%PDF-");
    let operation = Operation {
        validator: &validator,
        processor: &processor,
        verifier: &verifier,
    };
    let inputs: Vec<&Path> = paths.iter().map(Path::new).collect();
    let runner = JobRunner::new(jobs_dir, limits);
    let mut ready = runner
        .run_many(job_id("merge")?, &inputs, &operation, cancel.token())
        .map_err(|report| report_error(&report))?;
    let exported = ready.export_to(Path::new(destination));
    let report = ready.finish();
    let bytes = exported.map_err(job_error)?;
    Ok(TransformedPdf {
        bytes,
        notices: report.notices.into_iter().map(document_notice).collect(),
    })
}

struct ServiceMerge<'a, F> {
    engine: F,
    encoded: &'a Encoded,
    limits: JobLimits,
}

impl<F: Fn(MergeRequest) -> EngineOutcome> Processor for ServiceMerge<'_, F> {
    fn process(&self, context: &mut ProcessContext<'_>) -> Result<(), EngineError> {
        // Every input passes PaperWarden's pre-check here, in the app
        // process, before any of them reaches qpdf.
        let mut notices = Vec::new();
        let mut inputs = Vec::with_capacity(context.inputs().len());
        for input in context.inputs() {
            let mut bytes = Vec::new();
            File::open(input.path())?
                .take(input.len())
                .read_to_end(&mut bytes)?;
            let report = precheck(&bytes, &ScanLimits::default(), || context.checkpoint())?;
            notices.extend(report.notices());
            inputs.push(
                input
                    .path()
                    .to_str()
                    .ok_or(EngineError::Failed(
                        "the workspace path cannot be passed on",
                    ))?
                    .to_owned(),
            );
        }
        for notice in notices {
            context.notice(notice);
        }
        context.checkpoint()?;

        drop(context.create_output()?);
        let time_limit = context
            .remaining_time()
            .unwrap_or_else(|| self.limits.max_duration())
            .min(MAX_TIME_LIMIT);
        if time_limit.is_zero() {
            return Err(Interruption::TimedOut.into());
        }
        let output = context
            .output_path()
            .to_str()
            .ok_or(EngineError::Failed(
                "the workspace path cannot be passed on",
            ))?
            .to_owned();
        let request = MergeRequest {
            inputs,
            output,
            transform: self.encoded.0.clone(),
            max_input_bytes: self.limits.max_input_bytes(),
            max_output_bytes: self.limits.max_output_bytes(),
            time_limit_ms: u64::try_from(time_limit.as_millis())
                .unwrap_or(u64::MAX)
                .max(1),
            memory_budget_bytes: DEFAULT_MEMORY_BUDGET,
        };
        if outcome_result((self.engine)(request))? {
            context.notice(Notice::Repaired);
        }
        context.checkpoint()?;
        Ok(())
    }
}

pub(super) struct ServiceTransform<'a, F> {
    pub(super) engine: F,
    pub(super) transform: &'a Transform,
    pub(super) encoded: &'a Encoded,
    pub(super) limits: JobLimits,
}

impl<F: Fn(TransformRequest) -> EngineOutcome> Processor for ServiceTransform<'_, F> {
    fn process(&self, context: &mut ProcessContext<'_>) -> Result<(), EngineError> {
        // The pre-check runs here, in the app process: it is PaperWarden's own
        // bounded code. A password-protected input cannot be measured before
        // it is decrypted, so for Decrypt it runs on the result (verify).
        if !matches!(self.transform, Transform::Decrypt { .. }) {
            let mut bytes = Vec::new();
            File::open(context.input_path())?
                .take(context.input_len())
                .read_to_end(&mut bytes)?;
            let report = precheck(&bytes, &ScanLimits::default(), || context.checkpoint())?;
            drop(bytes);
            for notice in report.notices() {
                context.notice(notice);
            }
        }
        context.checkpoint()?;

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
        let request = TransformRequest {
            input: input.to_owned(),
            output: output.to_owned(),
            transform: self.encoded.0.clone(),
            max_input_bytes: self.limits.max_input_bytes(),
            max_output_bytes: self.limits.max_output_bytes(),
            time_limit_ms: u64::try_from(time_limit.as_millis())
                .unwrap_or(u64::MAX)
                .max(1),
            memory_budget_bytes: DEFAULT_MEMORY_BUDGET,
        };
        if outcome_result((self.engine)(request))? {
            context.notice(Notice::Repaired);
        }
        context.checkpoint()?;
        Ok(())
    }
}

/// Whether qpdf repaired the input, or why the transform failed.
fn outcome_result(outcome: EngineOutcome) -> Result<bool, EngineError> {
    let status = match outcome.end {
        EngineEnd::Finished => ServiceStatus::from_code(outcome.status),
        EngineEnd::TimedOut => return Err(Interruption::TimedOut.into()),
        EngineEnd::Died => return Err(EngineError::Failed("the PDF engine stopped")),
        EngineEnd::Unavailable => {
            return Err(EngineError::Failed("the PDF engine could not be started"))
        }
    };
    Err(match status {
        Some(ServiceStatus::Transformed) => return Ok(false),
        Some(ServiceStatus::TransformedRepaired) => return Ok(true),
        Some(ServiceStatus::TimedOut) => Interruption::TimedOut.into(),
        Some(ServiceStatus::OutputTooLarge) => EngineError::OutputLimit,
        Some(ServiceStatus::InputTooLarge) => EngineError::LimitExceeded("the file is too large"),
        Some(ServiceStatus::OutsideDocument) => {
            EngineError::Failed("the page range is outside the document")
        }
        Some(ServiceStatus::TransformFailed) => {
            EngineError::Failed("the PDF could not be processed")
        }
        Some(ServiceStatus::NotVerified) => EngineError::Failed("the result did not verify"),
        Some(
            ServiceStatus::InvalidRequest
            | ServiceStatus::AlreadyUsed
            | ServiceStatus::Unconfined
            | ServiceStatus::LibraryUnavailable
            | ServiceStatus::Unreadable
            | ServiceStatus::WriteFailed,
        ) => EngineError::Failed("the PDF engine could not run"),
        // Render, OCR and scan answers are never valid for a transform.
        Some(
            ServiceStatus::Rendered
            | ServiceStatus::OpenFailed
            | ServiceStatus::NoPages
            | ServiceStatus::TooManyPages
            | ServiceStatus::PageFailed
            | ServiceStatus::Recognized
            | ServiceStatus::Scanned
            | ServiceStatus::Searched,
        )
        | None => EngineError::Failed("the PDF engine gave an unknown answer"),
    })
}

/// The app's own check of the service's result: an unencrypted result must
/// pass the pre-check like any input; an encrypted one, which the pre-check
/// cannot read, must at least be a PDF. qpdf reopened both in the service.
struct TransformVerifier {
    encrypted: bool,
}

impl OutputVerifier for TransformVerifier {
    fn verify(&self, output: &Path, _len: u64) -> Result<(), Rejection> {
        let bytes = std::fs::read(output).map_err(|_| Rejection("the result cannot be read"))?;
        if self.encrypted {
            return if bytes.starts_with(b"%PDF-") {
                Ok(())
            } else {
                Err(Rejection("the result is not a PDF"))
            };
        }
        scan(&bytes, &ScanLimits::default(), &mut || Ok(()))
            .map(drop)
            .map_err(|_| Rejection("the result does not pass the PDF pre-check"))
    }
}

#[cfg(test)]
mod tests {
    use super::super::probe::BridgeErrorKind;
    use super::super::render::NEXT_JOB;
    use super::*;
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
                "pw-transform-{name}-{}-{}",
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

        fn destination(&self) -> String {
            self.root.join("out.pdf").to_string_lossy().into_owned()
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

    fn corpus(relative: &str) -> String {
        Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../tests/corpus")
            .join(relative)
            .to_string_lossy()
            .into_owned()
    }

    fn limits() -> JobLimits {
        JobLimits::new(64 << 20, 64 << 20, Duration::from_secs(30)).unwrap()
    }

    fn rewrite() -> PdfTransform {
        PdfTransform {
            kind: PdfTransformKind::Rewrite,
            quarter_turns: 0,
            first_page: 1,
            last_page: None,
            password: String::new(),
            owner_password: String::new(),
            compress_level: PdfCompressLevel::Balanced,
            clean: PdfClean::default(),
            order: Vec::new(),
            signature: None,
            redaction: None,
            answers: None,
        }
    }

    fn run(
        dirs: &Dirs,
        input: &str,
        transform: &PdfTransform,
        engine: impl Fn(TransformRequest) -> EngineOutcome,
    ) -> Result<TransformedPdf, BridgeError> {
        transform_with(
            input,
            &dirs.jobs(),
            &dirs.destination(),
            transform,
            &CancelHandle::new(),
            limits(),
            engine,
        )
    }

    fn finished(status: ServiceStatus) -> EngineOutcome {
        EngineOutcome {
            end: EngineEnd::Finished,
            status: status.code(),
        }
    }

    /// A service stand-in that "transforms" by copying a valid PDF.
    fn copy_of(
        source: String,
        status: ServiceStatus,
    ) -> impl Fn(TransformRequest) -> EngineOutcome {
        move |request| {
            fs::copy(&source, &request.output).unwrap();
            finished(status)
        }
    }

    #[test]
    fn the_service_gets_the_staged_copy_and_the_encoded_transform() {
        let dirs = Dirs::new("ok");
        let original = corpus("valid/pdf/two-pages-flate.pdf");
        let transform = PdfTransform {
            kind: PdfTransformKind::Rotate,
            quarter_turns: 3,
            first_page: 2,
            last_page: Some(2),
            ..rewrite()
        };
        let seen = RefCell::new(None);
        let done = run(&dirs, &original, &transform, |request| {
            assert_eq!(
                fs::read(&request.input).unwrap(),
                fs::read(&original).unwrap()
            );
            assert!(request.input.starts_with(&dirs.jobs()), "{}", request.input);
            assert!(
                request.output.starts_with(&dirs.jobs()),
                "{}",
                request.output
            );
            assert_eq!(fs::metadata(&request.output).unwrap().len(), 0);
            fs::copy(&original, &request.output).unwrap();
            *seen.borrow_mut() = Some(request);
            finished(ServiceStatus::Transformed)
        })
        .unwrap();

        assert_eq!(done.bytes, fs::metadata(&original).unwrap().len());
        assert!(done.notices.is_empty());
        let request = seen.into_inner().unwrap();
        assert_eq!(
            Transform::decode(&request.transform),
            Some(Transform::Rotate {
                rotation: Rotation::ThreeQuarters,
                pages: PageRange {
                    first: 2,
                    last: Some(2)
                },
            })
        );
        assert_eq!(request.max_input_bytes, 64 << 20);
        assert_eq!(request.max_output_bytes, 64 << 20);
        assert!((1..=30_000).contains(&request.time_limit_ms));
        assert_eq!(request.memory_budget_bytes, DEFAULT_MEMORY_BUDGET);
        dirs.assert_no_workspace();
    }

    #[test]
    fn a_repair_and_the_pre_checks_notices_travel_with_the_result() {
        let dirs = Dirs::new("notices");
        let input = corpus("security/pdf/javascript-openaction.pdf");
        let done = run(
            &dirs,
            &input,
            &rewrite(),
            copy_of(
                corpus("valid/pdf/one-page.pdf"),
                ServiceStatus::TransformedRepaired,
            ),
        )
        .unwrap();
        assert!(done.notices.contains(&DocumentNotice::Scripts));
        assert!(done.notices.contains(&DocumentNotice::Repaired));
        dirs.assert_no_workspace();
    }

    #[test]
    fn a_document_the_pre_check_refuses_never_reaches_the_service() {
        let dirs = Dirs::new("bomb");
        let error = run(
            &dirs,
            &corpus("security/pdf/flate-bomb.pdf"),
            &rewrite(),
            |_| panic!("the service was asked to transform a bomb"),
        )
        .unwrap_err();
        assert_eq!(error.kind, BridgeErrorKind::Refused);
        dirs.assert_no_workspace();
    }

    #[test]
    fn decrypt_skips_the_input_pre_check_but_checks_the_result() {
        let dirs = Dirs::new("decrypt");
        let decrypt = PdfTransform {
            kind: PdfTransformKind::Decrypt,
            password: "secret-made-up-for-the-test".into(),
            ..rewrite()
        };
        // The bomb would be refused by the input pre-check; Decrypt cannot
        // measure its input, so the service is asked, and the result checked.
        let bomb = corpus("security/pdf/flate-bomb.pdf");
        let error = run(
            &dirs,
            &bomb,
            &decrypt,
            copy_of(bomb.clone(), ServiceStatus::Transformed),
        )
        .unwrap_err();
        assert_eq!(error.kind, BridgeErrorKind::EngineFailed);
        assert!(!Path::new(&dirs.destination()).exists());
        dirs.assert_no_workspace();

        let done = run(
            &dirs,
            &bomb,
            &decrypt,
            copy_of(corpus("valid/pdf/one-page.pdf"), ServiceStatus::Transformed),
        )
        .unwrap();
        assert!(done.bytes > 0);
    }

    #[test]
    fn redacting_sends_the_boxes_to_the_service() {
        let dirs = Dirs::new("redact");
        let redaction = PdfRedaction {
            pages: vec![2, 1],
            areas: vec![10, 20, 3000, 1000, 0, 0, 65_535, 65_535],
        };
        let redact = PdfTransform {
            kind: PdfTransformKind::Redact,
            redaction: Some(redaction.clone()),
            ..rewrite()
        };
        let input = corpus("valid/pdf/two-pages-flate.pdf");
        let done = run(&dirs, &input, &redact, |request| {
            let area = |x, y, width, height| Placement {
                x,
                y,
                width,
                height,
            };
            assert_eq!(
                Transform::decode(&request.transform),
                Some(Transform::Redact {
                    marks: vec![
                        Redaction {
                            page: 2,
                            area: area(10, 20, 3000, 1000),
                        },
                        Redaction {
                            page: 1,
                            area: area(0, 0, 65_535, 65_535),
                        },
                    ]
                })
            );
            fs::copy(&request.input, &request.output).unwrap();
            finished(ServiceStatus::Transformed)
        })
        .unwrap();
        assert!(done.bytes > 0);

        // Boxes that don't match their pages, a box off the page, nothing
        // to redact, and no redaction at all are refused before any job.
        for bad in [
            Some(PdfRedaction {
                areas: vec![1, 2, 3],
                ..redaction.clone()
            }),
            Some(PdfRedaction {
                pages: vec![2],
                ..redaction.clone()
            }),
            Some(PdfRedaction {
                pages: vec![1],
                areas: vec![65_000, 0, 1000, 1],
            }),
            Some(PdfRedaction::default()),
            None,
        ] {
            let redact = PdfTransform {
                kind: PdfTransformKind::Redact,
                redaction: bad,
                ..rewrite()
            };
            let error = run(&dirs, &input, &redact, |_| unreachable!("no job runs")).unwrap_err();
            assert_eq!(error.kind, BridgeErrorKind::InvalidInput);
        }
        dirs.assert_no_workspace();
    }

    #[test]
    fn signing_sends_the_strokes_to_the_service() {
        let dirs = Dirs::new("sign");
        let signature = PdfSignature {
            page: 2,
            x: 10,
            y: 20,
            width: 3000,
            height: 1000,
            ink: PdfInk::Blue,
            stroke_lengths: vec![2, 1],
            points: vec![1, 2, 3, 4, 5, 6],
        };
        let sign = PdfTransform {
            kind: PdfTransformKind::Sign,
            signature: Some(signature.clone()),
            ..rewrite()
        };
        let input = corpus("valid/pdf/two-pages-flate.pdf");
        let done = run(&dirs, &input, &sign, |request| {
            assert_eq!(
                Transform::decode(&request.transform),
                Some(Transform::Sign {
                    signature: Signature {
                        page: 2,
                        place: Placement {
                            x: 10,
                            y: 20,
                            width: 3000,
                            height: 1000
                        },
                        ink: Ink::Blue,
                        strokes: vec![vec![(1, 2), (3, 4)], vec![(5, 6)]],
                    }
                })
            );
            fs::copy(&request.input, &request.output).unwrap();
            finished(ServiceStatus::Transformed)
        })
        .unwrap();
        assert!(done.bytes > 0);

        // Points that don't match the strokes, and no signature at all, are
        // refused before any job starts.
        for bad in [
            Some(PdfSignature {
                points: vec![1, 2, 3],
                ..signature.clone()
            }),
            Some(PdfSignature {
                stroke_lengths: vec![2, 2],
                ..signature
            }),
            None,
        ] {
            let sign = PdfTransform {
                kind: PdfTransformKind::Sign,
                signature: bad,
                ..rewrite()
            };
            let error = run(&dirs, &input, &sign, |_| unreachable!("no job runs")).unwrap_err();
            assert_eq!(error.kind, BridgeErrorKind::InvalidInput);
        }
        dirs.assert_no_workspace();
    }

    #[test]
    fn arranging_sends_the_page_order_to_the_service() {
        let dirs = Dirs::new("arrange");
        let arrange = PdfTransform {
            kind: PdfTransformKind::Arrange,
            order: vec![2, 1, 1],
            ..rewrite()
        };
        let input = corpus("valid/pdf/two-pages-flate.pdf");
        let done = run(&dirs, &input, &arrange, |request| {
            assert_eq!(
                Transform::decode(&request.transform),
                Some(Transform::Arrange {
                    order: vec![2, 1, 1]
                })
            );
            fs::copy(&request.input, &request.output).unwrap();
            finished(ServiceStatus::Transformed)
        })
        .unwrap();
        assert!(done.bytes > 0);
    }

    #[test]
    fn cleaning_sends_what_to_remove_to_the_service() {
        let dirs = Dirs::new("sanitize");
        let sanitize = PdfTransform {
            kind: PdfTransformKind::Sanitize,
            clean: PdfClean {
                metadata: true,
                comments: true,
                ..PdfClean::default()
            },
            ..rewrite()
        };
        let input = corpus("valid/pdf/one-page.pdf");
        let done = run(&dirs, &input, &sanitize, |request| {
            assert_eq!(
                Transform::decode(&request.transform),
                Some(Transform::Sanitize {
                    clean: Clean {
                        metadata: true,
                        comments: true,
                        ..Clean::default()
                    }
                })
            );
            fs::copy(&request.input, &request.output).unwrap();
            finished(ServiceStatus::Transformed)
        })
        .unwrap();
        assert!(done.bytes > 0);
    }

    #[test]
    fn compressing_sends_its_level_to_the_service() {
        let dirs = Dirs::new("compress");
        let compress = PdfTransform {
            kind: PdfTransformKind::Compress,
            compress_level: PdfCompressLevel::Smallest,
            ..rewrite()
        };
        let input = corpus("valid/pdf/one-page.pdf");
        let done = run(&dirs, &input, &compress, |request| {
            assert_eq!(
                Transform::decode(&request.transform),
                Some(Transform::Compress {
                    level: CompressLevel::Smallest
                })
            );
            // The service's answer: the same document, rewritten.
            fs::copy(&request.input, &request.output).unwrap();
            finished(ServiceStatus::Transformed)
        })
        .unwrap();
        assert!(done.bytes > 0);
        dirs.assert_no_workspace();
    }

    #[test]
    fn an_encrypted_result_must_be_a_pdf() {
        let dirs = Dirs::new("encrypt");
        let encrypt = PdfTransform {
            kind: PdfTransformKind::Encrypt,
            password: String::new(),
            owner_password: "owner-made-up-for-the-test".into(),
            ..rewrite()
        };
        let error = run(
            &dirs,
            &corpus("valid/pdf/one-page.pdf"),
            &encrypt,
            |request| {
                fs::write(&request.output, b"not a pdf").unwrap();
                finished(ServiceStatus::Transformed)
            },
        )
        .unwrap_err();
        assert_eq!(error.kind, BridgeErrorKind::EngineFailed);
        assert!(!Path::new(&dirs.destination()).exists());
        dirs.assert_no_workspace();
    }

    #[test]
    fn a_service_that_fails_dies_or_times_out_is_a_typed_error_and_leaves_nothing() {
        let ended = |end| EngineOutcome { end, status: -1 };
        let cases = [
            (ended(EngineEnd::Died), BridgeErrorKind::EngineFailed),
            (ended(EngineEnd::Unavailable), BridgeErrorKind::EngineFailed),
            (ended(EngineEnd::TimedOut), BridgeErrorKind::TimedOut),
            (finished(ServiceStatus::TimedOut), BridgeErrorKind::TimedOut),
            (
                finished(ServiceStatus::TransformFailed),
                BridgeErrorKind::EngineFailed,
            ),
            (
                finished(ServiceStatus::NotVerified),
                BridgeErrorKind::EngineFailed,
            ),
            (
                finished(ServiceStatus::OutsideDocument),
                BridgeErrorKind::EngineFailed,
            ),
            (
                finished(ServiceStatus::InputTooLarge),
                BridgeErrorKind::Refused,
            ),
            (
                finished(ServiceStatus::OutputTooLarge),
                BridgeErrorKind::EngineFailed,
            ),
            // A render answer is never a transform's.
            (
                finished(ServiceStatus::Rendered),
                BridgeErrorKind::EngineFailed,
            ),
            (
                EngineOutcome {
                    end: EngineEnd::Finished,
                    status: 99,
                },
                BridgeErrorKind::EngineFailed,
            ),
        ];
        for (outcome, kind) in cases {
            let dirs = Dirs::new("fails");
            let one = corpus("valid/pdf/one-page.pdf");
            let error = run(&dirs, &one, &rewrite(), |request| {
                // Even a valid PDF from a failed service is never exported:
                // only its answer decides.
                fs::copy(&one, &request.output).unwrap();
                outcome
            })
            .unwrap_err();
            assert_eq!(error.kind, kind, "{outcome:?}");
            assert!(!Path::new(&dirs.destination()).exists());
            dirs.assert_no_workspace();
        }
    }

    fn merge(
        dirs: &Dirs,
        inputs: &[String],
        engine: impl Fn(MergeRequest) -> EngineOutcome,
    ) -> Result<TransformedPdf, BridgeError> {
        merge_with(
            inputs,
            &dirs.jobs(),
            &dirs.destination(),
            &CancelHandle::new(),
            limits(),
            engine,
        )
    }

    #[test]
    fn a_merge_hands_the_staged_copies_to_the_service_in_order() {
        let dirs = Dirs::new("merge");
        let inputs = vec![
            corpus("valid/pdf/two-pages-flate.pdf"),
            corpus("valid/pdf/one-page.pdf"),
            corpus("security/pdf/javascript-openaction.pdf"),
        ];
        let seen = RefCell::new(None);
        let done = merge(&dirs, &inputs, |request| {
            assert_eq!(request.inputs.len(), 3);
            for (staged, original) in request.inputs.iter().zip(&inputs) {
                assert!(staged.starts_with(&dirs.jobs()), "{staged}");
                assert_eq!(fs::read(staged).unwrap(), fs::read(original).unwrap());
            }
            fs::copy(corpus("valid/pdf/one-page.pdf"), &request.output).unwrap();
            *seen.borrow_mut() = Some(request);
            finished(ServiceStatus::Transformed)
        })
        .unwrap();
        // The third input's scripts are flagged, as for any pre-checked input.
        assert!(done.notices.contains(&DocumentNotice::Scripts));
        let request = seen.into_inner().unwrap();
        assert_eq!(
            Transform::decode(&request.transform),
            Some(Transform::Merge { others: Vec::new() })
        );
        assert!((1..=30_000).contains(&request.time_limit_ms));
        dirs.assert_no_workspace();
    }

    #[test]
    fn a_bad_input_anywhere_never_reaches_the_service() {
        let dirs = Dirs::new("merge-bad");
        let one = corpus("valid/pdf/one-page.pdf");
        let not_pdf = dirs.root.join("not-a.pdf");
        fs::write(&not_pdf, b"MZ an executable").unwrap();
        let not_pdf = not_pdf.to_string_lossy().into_owned();
        let bomb = corpus("security/pdf/flate-bomb.pdf");
        for (inputs, kind) in [
            (vec![one.clone(), not_pdf], BridgeErrorKind::Refused),
            (vec![one.clone(), bomb], BridgeErrorKind::Refused),
            (vec![one.clone()], BridgeErrorKind::InvalidInput),
        ] {
            let error = merge(&dirs, &inputs, |_| panic!("the service was reached")).unwrap_err();
            assert_eq!(error.kind, kind, "{inputs:?}");
            assert!(!Path::new(&dirs.destination()).exists());
            dirs.assert_no_workspace();
        }
    }

    #[test]
    fn a_merged_result_must_pass_the_pre_check() {
        let dirs = Dirs::new("merge-verify");
        let inputs = vec![
            corpus("valid/pdf/one-page.pdf"),
            corpus("valid/pdf/one-page.pdf"),
        ];
        let error = merge(&dirs, &inputs, |request| {
            fs::copy(corpus("security/pdf/flate-bomb.pdf"), &request.output).unwrap();
            finished(ServiceStatus::Transformed)
        })
        .unwrap_err();
        assert_eq!(error.kind, BridgeErrorKind::EngineFailed);
        assert!(!Path::new(&dirs.destination()).exists());
        dirs.assert_no_workspace();
    }

    #[test]
    fn transforms_the_service_cannot_run_are_refused_before_staging() {
        let dirs = Dirs::new("invalid");
        let invalid = [
            PdfTransform {
                kind: PdfTransformKind::Rotate,
                quarter_turns: 4,
                ..rewrite()
            },
            PdfTransform {
                kind: PdfTransformKind::Decrypt,
                password: "x".repeat(paperwarden_qpdf::MAX_SPEC_BYTES),
                ..rewrite()
            },
            // Nothing to fill in, and more text than one job takes.
            PdfTransform {
                kind: PdfTransformKind::FillForm,
                ..rewrite()
            },
            PdfTransform {
                kind: PdfTransformKind::FillForm,
                answers: Some(
                    (0..9)
                        .map(|field| FormAnswer {
                            field,
                            value: "x".repeat(4000),
                        })
                        .collect(),
                ),
                ..rewrite()
            },
        ];
        for transform in invalid {
            let error = run(&dirs, &corpus("valid/pdf/one-page.pdf"), &transform, |_| {
                panic!("ran an invalid transform")
            })
            .unwrap_err();
            assert_eq!(error.kind, BridgeErrorKind::InvalidInput, "{transform:?}");
        }
        dirs.assert_no_workspace();
    }
}
