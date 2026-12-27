//! Searching a PDF's text with PDFium in another process, for what the user
//! may want to redact or for words they typed (roadmap phase 9).
//!
//! As for rendering, the job runs here, in the app process: the input is
//! staged into an isolated workspace, validated and pre-checked, and only
//! the PDFium step leaves the process. The service's answer is parsed and
//! checked here before any of it reaches the app. Nothing is exported, and
//! neither the query nor what was found is kept or logged.

use std::cell::RefCell;
use std::fs::File;
use std::io::Read;
use std::path::Path;

use flutter_rust_bridge::DartFnFuture;
use paperwarden_core::engine::{
    EngineError, Interruption, OutputVerifier, ProcessContext, Processor,
};
use paperwarden_core::sensitive::{SensitiveKind, MAX_QUERY_CHARS};
use paperwarden_core::validation::{MagicBytes, Rejection};
use paperwarden_core::{JobLimits, JobRunner, Operation};
use paperwarden_pdf::find::{split_finds, Finds, Query};
use paperwarden_pdf::precheck;
use paperwarden_pdf_scan::ScanLimits;
use paperwarden_service::{ServiceStatus, DEFAULT_MEMORY_BUDGET, MAX_TIME_LIMIT};

use super::probe::{BridgeError, BridgeErrorKind, CancelHandle};
use super::render::{job_id, report_error, EngineEnd, EngineOutcome};

/// What the search service is asked to do. Paths are inside the job's
/// workspace: the staged copy, never the original, and an output file that
/// already exists and is empty.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct FindServiceRequest {
    /// The staged copy of the input.
    pub input: String,
    /// The job's output file.
    pub output: String,
    /// The encoded query.
    pub query: Vec<u8>,
    /// The job's input limit.
    pub max_input_bytes: u64,
    /// The job's output limit.
    pub max_output_bytes: u64,
    /// The time left in the job, in milliseconds; at least 1.
    pub time_limit_ms: u64,
    /// Memory the search may use above the service's starting size.
    pub memory_budget_bytes: u64,
}

/// What a piece of text looks like.
#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
pub enum FindKind {
    /// An email address.
    Email,
    /// A phone number.
    Phone,
    /// A payment card number with a valid check digit.
    Card,
    /// An IBAN with valid check digits.
    BankAccount,
    /// A US social security number.
    SocialSecurity,
    /// An IPv4 address.
    IpAddress,
    /// The words that were searched for.
    Words,
}

/// One match.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct PdfFind {
    /// The page it is on, from 1.
    pub page: u32,
    /// What it looks like.
    pub kind: FindKind,
    /// Its text, on one line.
    pub text: String,
    /// Its boxes, one for each line it is on: left, top, width and height
    /// each, in 65535ths of the page as shown.
    pub areas: Vec<u16>,
}

/// What a search found.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct PdfFindings {
    /// Pages in the document.
    pub page_count: u32,
    /// Pages with no text to search, such as scans.
    pub pages_without_text: u32,
    /// Whether there was more than is listed.
    pub more: bool,
    /// The matches, in page order.
    pub finds: Vec<PdfFind>,
}

/// Searches the text of the PDF at `path` through the job runner, with
/// PDFium run by `engine`: for `words`, whatever their case, or, without
/// them, for text that looks sensitive.
///
/// `jobs_dir` is the directory for job workspaces. Not `sync`: the call
/// waits for the service on a worker thread.
///
/// # Errors
///
/// - [`BridgeErrorKind::InvalidInput`] for no words, or more than 100
///   characters of them.
/// - [`BridgeErrorKind::Unreadable`] if the file cannot be read.
/// - [`BridgeErrorKind::Refused`] if the pre-check or a limit refuses it.
/// - [`BridgeErrorKind::TimedOut`] past the job's time limit.
/// - [`BridgeErrorKind::Cancelled`] if `cancel` is cancelled.
/// - [`BridgeErrorKind::EngineFailed`] if the search failed, crashed, or
///   gave an answer that did not verify.
pub fn find_in_pdf(
    path: String,
    jobs_dir: String,
    words: Option<String>,
    cancel: &CancelHandle,
    engine: impl Fn(FindServiceRequest) -> DartFnFuture<EngineOutcome>,
) -> Result<PdfFindings, BridgeError> {
    find_with(
        &path,
        &jobs_dir,
        words,
        cancel,
        JobLimits::default(),
        |request| futures_executor::block_on(engine(request)),
    )
}

fn find_with(
    path: &str,
    jobs_dir: &str,
    words: Option<String>,
    cancel: &CancelHandle,
    limits: JobLimits,
    engine: impl Fn(FindServiceRequest) -> EngineOutcome,
) -> Result<PdfFindings, BridgeError> {
    let query = match words {
        None => Query::Sensitive,
        Some(words) if (1..=MAX_QUERY_CHARS).contains(&words.trim().chars().count()) => {
            Query::Words(words.trim().to_owned())
        }
        Some(_) => return Err(BridgeError::invalid_input("nothing to search for")),
    };
    let processor = ServiceFind {
        engine,
        query: query.encode(),
        limits,
        answer: RefCell::new(None),
    };
    let validator = MagicBytes::new(0, b"%PDF-");
    let operation = Operation {
        validator: &validator,
        processor: &processor,
        verifier: &FindsVerifier,
    };
    let ready = JobRunner::new(jobs_dir, limits)
        .run(job_id("find")?, Path::new(path), &operation, cancel.token())
        .map_err(|report| report_error(&report))?;
    // Nothing is exported: the finds go to the app, not to a file.
    drop(ready.finish());
    let finds = processor.answer.into_inner().ok_or_else(|| BridgeError {
        kind: BridgeErrorKind::EngineFailed,
        message: "the PDF engine gave no answer".to_owned(),
    })?;
    Ok(findings(finds))
}

fn findings(finds: Finds) -> PdfFindings {
    PdfFindings {
        page_count: finds.page_count,
        pages_without_text: finds.pages_without_text,
        more: finds.more,
        finds: finds
            .finds
            .into_iter()
            .map(|find| PdfFind {
                page: find.page.saturating_add(1),
                kind: match find.kind {
                    SensitiveKind::Email => FindKind::Email,
                    SensitiveKind::Phone => FindKind::Phone,
                    SensitiveKind::Card => FindKind::Card,
                    SensitiveKind::BankAccount => FindKind::BankAccount,
                    SensitiveKind::SocialSecurity => FindKind::SocialSecurity,
                    SensitiveKind::IpAddress => FindKind::IpAddress,
                    SensitiveKind::Words => FindKind::Words,
                },
                text: find.text,
                areas: find
                    .areas
                    .iter()
                    .flat_map(|area| [area.left, area.top, area.width, area.height])
                    .collect(),
            })
            .collect(),
    }
}

/// Accepts only a whole, well-formed answer.
struct FindsVerifier;

impl OutputVerifier for FindsVerifier {
    fn verify(&self, output: &Path, _len: u64) -> Result<(), Rejection> {
        let bytes = std::fs::read(output).map_err(|_| Rejection("the answer cannot be read"))?;
        split_finds(&bytes)
            .map(drop)
            .ok_or(Rejection("the answer is malformed"))
    }
}

struct ServiceFind<F> {
    engine: F,
    query: Vec<u8>,
    limits: JobLimits,
    answer: RefCell<Option<Finds>>,
}

impl<F: Fn(FindServiceRequest) -> EngineOutcome> Processor for ServiceFind<F> {
    fn process(&self, context: &mut ProcessContext<'_>) -> Result<(), EngineError> {
        // The service only sees documents that pass PaperWarden's own check.
        let mut bytes = Vec::new();
        File::open(context.input_path())?
            .take(context.input_len())
            .read_to_end(&mut bytes)?;
        precheck(&bytes, &ScanLimits::default(), || context.checkpoint())?;
        drop(bytes);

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
        outcome_result((self.engine)(FindServiceRequest {
            input: input.to_owned(),
            output: output.to_owned(),
            query: self.query.clone(),
            max_input_bytes: self.limits.max_input_bytes(),
            max_output_bytes: self.limits.max_output_bytes(),
            time_limit_ms: u64::try_from(time_limit.as_millis())
                .unwrap_or(u64::MAX)
                .max(1),
            memory_budget_bytes: DEFAULT_MEMORY_BUDGET,
        }))?;
        context.checkpoint()?;

        let mut answer = Vec::new();
        File::open(context.output_path())?
            .take(self.limits.max_output_bytes())
            .read_to_end(&mut answer)?;
        let finds = split_finds(&answer).ok_or(EngineError::Failed(
            "the PDF engine gave a malformed answer",
        ))?;
        *self.answer.borrow_mut() = Some(finds);
        Ok(())
    }
}

fn outcome_result(outcome: EngineOutcome) -> Result<(), EngineError> {
    let status = match outcome.end {
        EngineEnd::Finished => ServiceStatus::from_code(outcome.status),
        EngineEnd::TimedOut => return Err(Interruption::TimedOut.into()),
        EngineEnd::Died => return Err(EngineError::Failed("the PDF engine stopped")),
        EngineEnd::Unavailable => {
            return Err(EngineError::Failed("the PDF engine could not be started"))
        }
    };
    Err(match status {
        Some(ServiceStatus::Searched) => return Ok(()),
        Some(ServiceStatus::TimedOut) => Interruption::TimedOut.into(),
        Some(ServiceStatus::OutputTooLarge) => EngineError::OutputLimit,
        Some(ServiceStatus::InputTooLarge) => EngineError::LimitExceeded("the file is too large"),
        Some(ServiceStatus::TooManyPages) => {
            EngineError::LimitExceeded("the PDF has too many pages")
        }
        Some(ServiceStatus::OpenFailed) => EngineError::Failed("the PDF could not be opened"),
        Some(ServiceStatus::NoPages) => EngineError::Failed("the PDF has no pages"),
        _ => EngineError::Failed("the PDF engine could not run"),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use paperwarden_pdf::find::{write_finds, Area, Find};
    use std::path::PathBuf;
    use std::sync::atomic::Ordering;

    struct Dirs(PathBuf);

    impl Dirs {
        fn new() -> Self {
            let root = std::env::temp_dir().join(format!(
                "pw-find-{}-{}",
                std::process::id(),
                super::super::render::NEXT_JOB.fetch_add(1, Ordering::Relaxed)
            ));
            std::fs::create_dir_all(&root).unwrap();
            Self(root)
        }
    }

    impl Drop for Dirs {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn corpus(relative: &str) -> String {
        Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../tests/corpus")
            .join(relative)
            .to_string_lossy()
            .into_owned()
    }

    fn run(
        fixture: &str,
        words: Option<&str>,
        engine: impl Fn(FindServiceRequest) -> EngineOutcome,
    ) -> Result<PdfFindings, BridgeError> {
        let dirs = Dirs::new();
        let jobs = dirs.0.join("jobs");
        let result = find_with(
            &corpus(fixture),
            &jobs.to_string_lossy(),
            words.map(str::to_owned),
            &CancelHandle::new(),
            JobLimits::default(),
            engine,
        );
        let left = std::fs::read_dir(&jobs).map_or(0, Iterator::count);
        assert_eq!(left, 0, "a workspace was left behind");
        result
    }

    fn finished(status: ServiceStatus) -> EngineOutcome {
        EngineOutcome {
            end: EngineEnd::Finished,
            status: status.code(),
        }
    }

    fn one_find() -> Finds {
        Finds {
            page_count: 2,
            pages_without_text: 1,
            more: false,
            finds: vec![Find {
                page: 1,
                kind: SensitiveKind::Card,
                text: "4111 1111 1111 1111".into(),
                areas: vec![Area {
                    left: 1,
                    top: 2,
                    width: 3,
                    height: 4,
                }],
            }],
        }
    }

    #[test]
    fn finds_cross_the_bridge_with_pages_from_one() {
        let found = run("valid/pdf/two-pages-flate.pdf", None, |request| {
            assert_eq!(Query::decode(&request.query), Some(Query::Sensitive));
            write_finds(&mut File::create(request.output).unwrap(), &one_find()).unwrap();
            finished(ServiceStatus::Searched)
        })
        .unwrap();
        assert_eq!((found.page_count, found.pages_without_text), (2, 1));
        assert_eq!(found.finds.len(), 1);
        assert_eq!(found.finds[0].page, 2);
        assert_eq!(found.finds[0].kind, FindKind::Card);
        assert_eq!(found.finds[0].areas, [1, 2, 3, 4]);
    }

    #[test]
    fn words_are_trimmed_and_bounded() {
        run("valid/pdf/one-page.pdf", Some(" John Smith "), |request| {
            assert_eq!(
                Query::decode(&request.query),
                Some(Query::Words("John Smith".into()))
            );
            write_finds(&mut File::create(request.output).unwrap(), &one_find()).unwrap();
            finished(ServiceStatus::Searched)
        })
        .unwrap();
        for bad in ["  ".to_owned(), "x".repeat(MAX_QUERY_CHARS + 1)] {
            let error = run("valid/pdf/one-page.pdf", Some(&bad), |_| unreachable!()).unwrap_err();
            assert_eq!(error.kind, BridgeErrorKind::InvalidInput);
        }
        // The longest query in the longest characters still fits.
        let long = Query::Words("\u{1f600}".repeat(MAX_QUERY_CHARS));
        assert_eq!(Query::decode(&long.encode()), Some(long));
    }

    #[test]
    fn a_malformed_or_failed_answer_is_an_error() {
        let garbage = run("valid/pdf/one-page.pdf", None, |request| {
            std::fs::write(request.output, b"PWF1 garbage").unwrap();
            finished(ServiceStatus::Searched)
        });
        assert_eq!(garbage.unwrap_err().kind, BridgeErrorKind::EngineFailed);
        for (outcome, kind) in [
            (finished(ServiceStatus::TimedOut), BridgeErrorKind::TimedOut),
            (
                finished(ServiceStatus::TooManyPages),
                BridgeErrorKind::Refused,
            ),
            (
                finished(ServiceStatus::Rendered),
                BridgeErrorKind::EngineFailed,
            ),
            (
                EngineOutcome {
                    end: EngineEnd::Died,
                    status: -1,
                },
                BridgeErrorKind::EngineFailed,
            ),
        ] {
            let error = run("valid/pdf/one-page.pdf", None, |_| outcome).unwrap_err();
            assert_eq!(error.kind, kind);
        }
    }

    #[test]
    fn a_refused_document_never_reaches_the_engine() {
        for fixture in ["security/pdf/flate-bomb.pdf", "valid/minimal.txt"] {
            let error = run(fixture, None, |_| unreachable!("the engine ran")).unwrap_err();
            assert_eq!(error.kind, BridgeErrorKind::Refused, "{fixture}");
        }
    }
}
