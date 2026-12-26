//! Reading a PDF's form fields with qpdf in another process (roadmap
//! phase 10). Filling them in is a transform ([`super::transform`]).
//!
//! The job is a transform's: staged, pre-checked, and run by the isolated
//! service. Its result is a list of fields, not a PDF, and is parsed and
//! checked here before any of it reaches the app. Nothing is exported, and
//! no value is kept or logged.

use std::cell::RefCell;
use std::fs::File;
use std::io::Read;
use std::path::Path;

use flutter_rust_bridge::{frb, DartFnFuture};
use paperwarden_core::engine::{EngineError, OutputVerifier, ProcessContext, Processor};
use paperwarden_core::validation::{MagicBytes, Rejection};
use paperwarden_core::{JobLimits, JobRunner, Operation};
use paperwarden_qpdf::form::{split_form, Field, FieldKind, MAX_FORM_BYTES};
use paperwarden_qpdf::Transform;

use super::probe::{BridgeError, BridgeErrorKind, CancelHandle};
use super::render::{job_id, report_error, EngineOutcome};
use super::transform::{Encoded, ServiceTransform, TransformRequest};

/// What a form field takes.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum FormFieldKind {
    /// Text.
    Text,
    /// On or off.
    Check,
    /// One of the options, or none.
    Choice,
}

/// A field the user can fill in.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct FormField {
    /// Its number, for the answer.
    pub id: u32,
    /// The page it is on, from 1.
    pub page: u32,
    /// What it takes.
    pub kind: FormFieldKind,
    /// For text: whether it may have several lines.
    pub multiline: bool,
    /// For text: the most characters it takes; 0 for no limit.
    pub max_chars: u32,
    /// For a choice: whether other text may be typed.
    pub editable: bool,
    /// Whether the form asks for it to be filled in.
    pub required: bool,
    /// What the form calls it; may be empty.
    pub label: String,
    /// Its value: text, the chosen option, or `"1"` for a check that is on.
    /// Empty for none.
    pub value: String,
    /// The options of a choice.
    pub options: Vec<String>,
}

impl From<Field> for FormField {
    fn from(field: Field) -> Self {
        let (kind, multiline, max_chars, editable) = match field.kind {
            FieldKind::Text {
                multiline,
                max_chars,
            } => (FormFieldKind::Text, multiline, max_chars, false),
            FieldKind::Check => (FormFieldKind::Check, false, 0, false),
            FieldKind::Choice { editable } => (FormFieldKind::Choice, false, 0, editable),
        };
        Self {
            id: field.id,
            page: field.page.saturating_add(1),
            kind,
            multiline,
            max_chars,
            editable,
            required: field.required,
            label: field.label,
            value: field.value,
            options: field.options,
        }
    }
}

/// Whether all of `text` can be drawn in a form field: Latin letters, digits
/// and common signs, the characters of the font every PDF viewer has.
#[frb(sync)]
#[must_use]
pub fn form_text_drawable(text: String) -> bool {
    paperwarden_qpdf::form::drawable(&text)
}

/// The fields of the PDF at `path` a user can fill in, in reading order;
/// empty if it has none. qpdf is run by `engine`.
///
/// `jobs_dir` is the directory for job workspaces. Not `sync`: the call
/// waits for the service on a worker thread.
///
/// # Errors
///
/// - [`BridgeErrorKind::Unreadable`] if the file cannot be read.
/// - [`BridgeErrorKind::Refused`] if the pre-check or a limit refuses it.
/// - [`BridgeErrorKind::TimedOut`] past the job's time limit.
/// - [`BridgeErrorKind::Cancelled`] if `cancel` is cancelled.
/// - [`BridgeErrorKind::EngineFailed`] if qpdf failed, crashed, or gave an
///   answer that is not a list of fields.
pub fn read_form(
    path: String,
    jobs_dir: String,
    cancel: &CancelHandle,
    engine: impl Fn(TransformRequest) -> DartFnFuture<EngineOutcome>,
) -> Result<Vec<FormField>, BridgeError> {
    read_with(&path, &jobs_dir, cancel, JobLimits::default(), |request| {
        futures_executor::block_on(engine(request))
    })
}

fn read_with(
    path: &str,
    jobs_dir: &str,
    cancel: &CancelHandle,
    limits: JobLimits,
    engine: impl Fn(TransformRequest) -> EngineOutcome,
) -> Result<Vec<FormField>, BridgeError> {
    let encoded = Encoded(
        Transform::ReadForm
            .encode()
            .map_err(|error| BridgeError::invalid_input(error.to_string()))?,
    );
    let processor = FormReader {
        transform: ServiceTransform {
            engine,
            transform: &Transform::ReadForm,
            encoded: &encoded,
            limits,
        },
        fields: RefCell::new(None),
    };
    let validator = MagicBytes::new(0, b"%PDF-");
    let operation = Operation {
        validator: &validator,
        processor: &processor,
        verifier: &FormVerifier,
    };
    let ready = JobRunner::new(jobs_dir, limits)
        .run(job_id("form")?, Path::new(path), &operation, cancel.token())
        .map_err(|report| report_error(&report))?;
    // Nothing is exported: the fields go to the app, not to a file.
    drop(ready.finish());
    let fields = processor.fields.into_inner().ok_or_else(|| BridgeError {
        kind: BridgeErrorKind::EngineFailed,
        message: "the PDF engine gave no answer".to_owned(),
    })?;
    Ok(fields.into_iter().map(FormField::from).collect())
}

fn read_answer(output: &Path) -> std::io::Result<Vec<u8>> {
    let mut bytes = Vec::new();
    // One byte over the limit, so that a longer answer is refused, not cut.
    File::open(output)?
        .take(MAX_FORM_BYTES as u64 + 1)
        .read_to_end(&mut bytes)?;
    Ok(bytes)
}

struct FormReader<'a, F> {
    transform: ServiceTransform<'a, F>,
    fields: RefCell<Option<Vec<Field>>>,
}

impl<F: Fn(TransformRequest) -> EngineOutcome> Processor for FormReader<'_, F> {
    fn process(&self, context: &mut ProcessContext<'_>) -> Result<(), EngineError> {
        self.transform.process(context)?;
        let fields = split_form(&read_answer(context.output_path())?).ok_or(
            EngineError::Failed("the PDF engine gave a malformed answer"),
        )?;
        *self.fields.borrow_mut() = Some(fields);
        Ok(())
    }
}

/// Accepts only a whole, well-formed list.
struct FormVerifier;

impl OutputVerifier for FormVerifier {
    fn verify(&self, output: &Path, _len: u64) -> Result<(), Rejection> {
        read_answer(output)
            .ok()
            .and_then(|bytes| split_form(&bytes))
            .map(drop)
            .ok_or(Rejection("the answer is malformed"))
    }
}

#[cfg(test)]
mod tests {
    use super::super::render::{EngineEnd, NEXT_JOB};
    use super::*;
    use paperwarden_qpdf::form::write_form;
    use paperwarden_service::ServiceStatus;
    use std::sync::atomic::Ordering;

    fn run(
        fixture: &str,
        engine: impl Fn(TransformRequest) -> EngineOutcome,
    ) -> Result<Vec<FormField>, BridgeError> {
        let root = std::env::temp_dir().join(format!(
            "pw-form-{}-{}",
            std::process::id(),
            NEXT_JOB.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir_all(&root).unwrap();
        let jobs = root.join("jobs");
        let corpus = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../tests/corpus");
        let result = read_with(
            &corpus.join(fixture).to_string_lossy(),
            &jobs.to_string_lossy(),
            &CancelHandle::new(),
            JobLimits::default(),
            engine,
        );
        let left = std::fs::read_dir(&jobs).map_or(0, Iterator::count);
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(left, 0, "a workspace was left behind");
        result
    }

    fn answered(request: &TransformRequest, bytes: &[u8]) -> EngineOutcome {
        std::fs::write(&request.output, bytes).unwrap();
        EngineOutcome {
            end: EngineEnd::Finished,
            status: ServiceStatus::Transformed.code(),
        }
    }

    #[test]
    fn fields_cross_the_bridge_with_pages_from_one() {
        let field = Field {
            id: 4,
            page: 1,
            kind: FieldKind::Choice { editable: true },
            required: true,
            label: "Country".into(),
            value: "Poland".into(),
            options: vec!["Poland".into()],
        };
        let fields = run("valid/pdf/two-pages-flate.pdf", |request| {
            assert_eq!(
                Transform::decode(&request.transform),
                Some(Transform::ReadForm)
            );
            answered(&request, &write_form(std::slice::from_ref(&field)))
        })
        .unwrap();
        assert_eq!(fields.len(), 1);
        assert_eq!((fields[0].id, fields[0].page), (4, 2));
        assert_eq!(fields[0].kind, FormFieldKind::Choice);
        assert!(fields[0].editable && fields[0].required);
    }

    #[test]
    fn a_malformed_answer_or_a_refused_file_is_an_error() {
        let error = run("valid/pdf/one-page.pdf", |request| {
            answered(&request, b"%PDF-1.7")
        });
        assert_eq!(error.unwrap_err().kind, BridgeErrorKind::EngineFailed);
        let error = run("security/pdf/flate-bomb.pdf", |_| unreachable!());
        assert_eq!(error.unwrap_err().kind, BridgeErrorKind::Refused);
    }
}
