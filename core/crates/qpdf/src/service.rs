//! qpdf in the isolated Android service process (#80, ADR-0008).
//!
//! Like PDFium (#59), qpdf never runs in the app process on Android.
//! `RenderService`, an `android:isolatedProcess`, is handed the staged input,
//! the job's output and the encoded transform ([`Transform::encode`]) as file
//! descriptors, and calls [`serve`]. It confines the process exactly as a
//! render does ([`paperwarden_service::run_confined`]: watchdog, address-space
//! ceiling, one job per process), then runs [`transform_job`]:
//!
//! 1. the transform is decoded, and the input read, within its limit;
//! 2. qpdf transforms it in memory ([`transform_bytes`]): an isolated process
//!    cannot open files by path, and needs none;
//! 3. qpdf reopens the result and counts its pages;
//! 4. only then, and only before the deadline, is the result written.
//!
//! The app runs PaperWarden's pre-check before the service starts and again
//! on an unencrypted result; qpdf itself never runs there.
//!
//! Redact (roadmap phase 9) also needs PDFium, which shares the process:
//! [`serve_drawing`] is handed a way to open a PDF for drawing ([`Pages`]).
//! Each redacted page is drawn, its boxes burnt in, and qpdf puts the
//! pictures in place; then PDFium opens the result, which is written only if
//! no redacted page has any text left (`PRODUCT_INVARIANTS.md` 13).

use crate::redact::{self, Drawing, Redaction};
use crate::{
    merge_bytes, redact_bytes, transform_bytes, Outcome, QpdfError, Transform, Transformed,
    MAX_SPEC_BYTES,
};
use paperwarden_core::runner::MAX_INPUTS;
use paperwarden_service::{read_bounded, Capped};
pub use paperwarden_service::{JobBounds, ServiceStatus};
use std::fs::File;
use std::io::{Read, Write};
use std::time::Instant;

/// A PDF open for drawing, for Redact: PDFium in the service process.
pub trait Pages {
    /// The number of pages.
    fn count(&self) -> u32;
    /// Page `index`'s size as shown (after its crop box and `/Rotate`), in
    /// points; `None` if it cannot be read.
    fn size(&mut self, index: u32) -> Option<(f64, f64)>;
    /// Page `index` drawn as shown, at most `max_side` pixels along its
    /// longer side; `None` if it cannot be drawn. Its size in points is
    /// filled in by the caller.
    fn draw(&mut self, index: u32, max_side: u32) -> Option<Drawing>;
    /// Page `index`'s text; `None` if it cannot be read.
    fn text(&mut self, index: u32) -> Option<String>;
}

/// Opens a PDF for [`Pages`]: [`ServiceStatus::LibraryUnavailable`] without
/// the engine, [`ServiceStatus::OpenFailed`] or
/// [`ServiceStatus::TooManyPages`] for a PDF it cannot open.
pub type Open<'f> = &'f dyn for<'b> Fn(&'b [u8]) -> Result<Box<dyn Pages + 'b>, ServiceStatus>;

/// Confines this process within `bounds`, then runs the transform read from
/// `spec` on the PDF read from `input`, writing the result to `output`.
/// Redact is refused: see [`serve_drawing`].
///
/// Call it only in the service process: it sets process-wide limits that
/// cannot be undone, and the watchdog kills the process at the time limit.
pub fn serve(input: File, output: File, spec: File, bounds: &JobBounds) -> ServiceStatus {
    serve_with_pages(input, output, spec, bounds, None)
}

/// [`serve`], with `open` to draw pages for Redact.
pub fn serve_drawing(
    input: File,
    output: File,
    spec: File,
    bounds: &JobBounds,
    open: Open<'_>,
) -> ServiceStatus {
    serve_with_pages(input, output, spec, bounds, Some(open))
}

fn serve_with_pages(
    input: File,
    output: File,
    spec: File,
    bounds: &JobBounds,
    open: Option<Open<'_>>,
) -> ServiceStatus {
    if !bounds.is_valid() {
        return ServiceStatus::InvalidRequest;
    }
    // At most MAX_SPEC_BYTES, read before anything else.
    let spec = match read_bounded(spec, MAX_SPEC_BYTES as u64) {
        Ok(Some(spec)) => Spec(spec),
        Ok(None) | Err(_) => return ServiceStatus::InvalidRequest,
    };
    paperwarden_service::run_confined(bounds, |deadline| {
        job(vec![&input], &output, &spec.0, bounds, deadline, open)
    })
}

/// [`serve`] for a job over several inputs, in order (#84): a merge of the
/// job's staged inputs. `spec` is the encoded transform, already read from
/// the handoff ([`split_handoff`]).
///
/// Call it only in the service process, as [`serve`].
pub fn serve_many(
    inputs: Vec<File>,
    output: File,
    spec: &[u8],
    bounds: &JobBounds,
) -> ServiceStatus {
    if !bounds.is_valid() {
        return ServiceStatus::InvalidRequest;
    }
    paperwarden_service::run_confined(bounds, |deadline| {
        transform_job_many(inputs.iter().collect(), &output, spec, bounds, deadline)
    })
}

/// The longest handoff [`split_handoff`] reads: the input count, one
/// descriptor per input, and the encoded transform.
pub const MAX_HANDOFF_BYTES: usize = 4 + 4 * MAX_INPUTS + MAX_SPEC_BYTES;

/// Splits what `RenderService` writes into the job's pipe for a merge (#84):
/// the number of inputs (`u32`, little-endian, 1 to [`MAX_INPUTS`]), each
/// input's file descriptor in order (`i32`, never negative), then the encoded
/// transform. `None` for anything else.
///
/// The descriptors are the service's own, detached for Rust to own; the
/// handoff never leaves the service process.
pub fn split_handoff(bytes: &[u8]) -> Option<(Vec<i32>, &[u8])> {
    let (count, rest) = bytes.split_at_checked(4)?;
    let count = usize::try_from(u32::from_le_bytes(count.try_into().ok()?)).ok()?;
    if count == 0 || count > MAX_INPUTS {
        return None;
    }
    let (descriptors, spec) = rest.split_at_checked(count.checked_mul(4)?)?;
    let (chunks, _) = descriptors.as_chunks::<4>();
    let descriptors: Vec<i32> = chunks
        .iter()
        .map(|chunk| i32::from_le_bytes(*chunk))
        .collect();
    if descriptors.len() != count || descriptors.iter().any(|&fd| fd < 0) {
        return None;
    }
    Some((descriptors, spec))
}

/// The encoded transform, cleared on drop: it can hold passwords.
struct Spec(Vec<u8>);

impl Drop for Spec {
    fn drop(&mut self) {
        self.0.fill(0);
        std::hint::black_box(&self.0);
    }
}

/// The job [`serve`] runs once the process is confined. Public for tests,
/// which must never confine the test process.
pub fn transform_job(
    input: impl Read,
    output: impl Write,
    spec: &[u8],
    bounds: &JobBounds,
    deadline: Instant,
) -> ServiceStatus {
    transform_job_many(vec![input], output, spec, bounds, deadline)
}

/// [`transform_job`] with `open` to draw pages for Redact. Public for tests,
/// which must never confine the test process.
pub fn transform_job_drawing(
    input: impl Read,
    output: impl Write,
    spec: &[u8],
    bounds: &JobBounds,
    deadline: Instant,
    open: Open<'_>,
) -> ServiceStatus {
    job(vec![input], output, spec, bounds, deadline, Some(open))
}

/// [`transform_job`] over an ordered list of inputs (#84): a merge takes two
/// or more, every other transform exactly one. The inputs share the input
/// limit. Public for tests, which must never confine the test process.
pub fn transform_job_many(
    inputs: Vec<impl Read>,
    output: impl Write,
    spec: &[u8],
    bounds: &JobBounds,
    deadline: Instant,
) -> ServiceStatus {
    job(inputs, output, spec, bounds, deadline, None)
}

fn job(
    inputs: Vec<impl Read>,
    output: impl Write,
    spec: &[u8],
    bounds: &JobBounds,
    deadline: Instant,
    open: Option<Open<'_>>,
) -> ServiceStatus {
    let Some(transform) = Transform::decode(spec) else {
        return ServiceStatus::InvalidRequest;
    };
    let merging = matches!(transform, Transform::Merge { .. });
    if (merging && inputs.len() < 2) || (!merging && inputs.len() != 1) {
        return ServiceStatus::InvalidRequest;
    }
    let mut documents = Vec::with_capacity(inputs.len());
    let mut left = bounds.max_input_bytes;
    for input in inputs {
        match read_bounded(input, left) {
            Ok(Some(bytes)) => {
                left = left.saturating_sub(bytes.len() as u64);
                documents.push(bytes);
            }
            Ok(None) => return ServiceStatus::InputTooLarge,
            Err(_) => return ServiceStatus::Unreadable,
        }
    }
    let first = documents.first().map(Vec::as_slice).unwrap_or_default();
    let result = match (&transform, open) {
        (Transform::Redact { marks }, Some(open)) => {
            redacted(first, marks, open, bounds.max_output_bytes, deadline)
        }
        (Transform::Redact { .. }, None) => Err(ServiceStatus::LibraryUnavailable),
        _ if merging => {
            let slices: Vec<&[u8]> = documents.iter().map(Vec::as_slice).collect();
            merge_bytes(&slices, bounds.max_output_bytes).map_err(status)
        }
        _ => transform_bytes(first, &transform, bounds.max_output_bytes).map_err(status),
    };
    let transformed = match result {
        Ok(transformed) => transformed,
        Err(status) => return status,
    };
    drop(documents);
    // qpdf cannot be interrupted; a result that comes too late is dropped.
    if Instant::now() >= deadline {
        return ServiceStatus::TimedOut;
    }
    let mut output = Capped::new(output, bounds.max_output_bytes);
    if output
        .write_all(&transformed.bytes)
        .and_then(|()| output.flush())
        .is_err()
    {
        return ServiceStatus::WriteFailed;
    }
    match transformed.outcome {
        Outcome::Clean => ServiceStatus::Transformed,
        Outcome::Repaired => ServiceStatus::TransformedRepaired,
    }
}

/// Redacts `input`: draws each page with marks, burns them in, has qpdf put
/// the pictures in place, and checks that PDFium finds no text left on
/// those pages of the result.
fn redacted(
    input: &[u8],
    marks: &[Redaction],
    open: Open<'_>,
    limit: u64,
    deadline: Instant,
) -> Result<Transformed, ServiceStatus> {
    redact::check(marks).map_err(status)?;
    let indexes = redact::pages(marks);
    let mut burned = Vec::with_capacity(indexes.len());
    {
        let mut pages = open(input)?;
        if indexes.iter().any(|&index| index >= pages.count()) {
            return Err(ServiceStatus::OutsideDocument);
        }
        for &index in &indexes {
            if Instant::now() >= deadline {
                return Err(ServiceStatus::TimedOut);
            }
            let (width_pt, height_pt) = pages.size(index).ok_or(ServiceStatus::PageFailed)?;
            let drawing = pages
                .draw(index, redact::side_for(width_pt, height_pt))
                .ok_or(ServiceStatus::PageFailed)?;
            let drawing = Drawing {
                width_pt,
                height_pt,
                ..drawing
            };
            burned.push(redact::burn(drawing, marks, index).ok_or(ServiceStatus::TransformFailed)?);
        }
    }
    let result = redact_bytes(input, marks, &burned, limit).map_err(status)?;
    drop(burned);
    if Instant::now() >= deadline {
        return Err(ServiceStatus::TimedOut);
    }
    // The result must open, and no redacted page may have any text.
    let mut check = open(&result.bytes).map_err(|_| ServiceStatus::NotVerified)?;
    if check.count() != result.pages {
        return Err(ServiceStatus::NotVerified);
    }
    for &index in &indexes {
        match check.text(index) {
            Some(text) if text.trim().is_empty() => {}
            _ => return Err(ServiceStatus::NotVerified),
        }
    }
    drop(check);
    Ok(result)
}

fn status(error: QpdfError) -> ServiceStatus {
    match error {
        QpdfError::Unavailable => ServiceStatus::LibraryUnavailable,
        QpdfError::InvalidArgument(_) => ServiceStatus::InvalidRequest,
        QpdfError::Failed => ServiceStatus::TransformFailed,
        QpdfError::OutsideDocument => ServiceStatus::OutsideDocument,
        QpdfError::OutputTooLarge => ServiceStatus::OutputTooLarge,
        QpdfError::NotVerified => ServiceStatus::NotVerified,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;
    use std::time::Instant;

    fn bounds() -> JobBounds {
        JobBounds {
            max_input_bytes: 1 << 20,
            max_output_bytes: 1 << 20,
            time_limit: Duration::from_secs(10),
            memory_budget: 512 << 20,
        }
    }

    #[test]
    fn a_transform_that_does_not_decode_is_refused_before_reading() {
        struct Unread;
        impl Read for Unread {
            fn read(&mut self, _: &mut [u8]) -> std::io::Result<usize> {
                panic!("read the input for an invalid transform")
            }
        }
        let status = transform_job(Unread, std::io::sink(), b"PWT1", &bounds(), Instant::now());
        assert_eq!(status, ServiceStatus::InvalidRequest);
    }

    #[test]
    fn the_handoff_carries_descriptors_then_the_transform() {
        let spec = Transform::Merge { others: Vec::new() }.encode().unwrap();
        let mut handoff = 3_u32.to_le_bytes().to_vec();
        for fd in [7_i32, 8, 9] {
            handoff.extend_from_slice(&fd.to_le_bytes());
        }
        handoff.extend_from_slice(&spec);
        assert_eq!(split_handoff(&handoff), Some((vec![7, 8, 9], &spec[..])));

        // No descriptors, too many, a short list, or a negative one: refused.
        let mut refused = vec![0_u32.to_le_bytes().to_vec()];
        let too_many = u32::try_from(paperwarden_core::runner::MAX_INPUTS + 1).unwrap();
        refused.push(too_many.to_le_bytes().to_vec());
        let mut short = 2_u32.to_le_bytes().to_vec();
        short.extend_from_slice(&5_i32.to_le_bytes());
        refused.push(short);
        let mut negative = 1_u32.to_le_bytes().to_vec();
        negative.extend_from_slice(&(-1_i32).to_le_bytes());
        negative.extend_from_slice(&spec);
        refused.push(negative);
        refused.push(Vec::new());
        for bytes in refused {
            assert_eq!(split_handoff(&bytes), None, "{bytes:?}");
        }
    }

    #[test]
    fn the_number_of_inputs_must_match_the_transform() {
        let two = || vec![&b"%PDF-"[..], &b"%PDF-"[..]];
        let rewrite = Transform::Rewrite.encode().unwrap();
        let merge = Transform::Merge { others: Vec::new() }.encode().unwrap();
        let later = Instant::now() + Duration::from_secs(10);
        // Two inputs for a single-input transform, one for a merge, none.
        for (inputs, spec) in [
            (two(), &rewrite),
            (vec![&b"%PDF-"[..]], &merge),
            (Vec::new(), &merge),
        ] {
            let status = transform_job_many(inputs, std::io::sink(), spec, &bounds(), later);
            assert_eq!(status, ServiceStatus::InvalidRequest);
        }
    }

    #[test]
    fn every_qpdf_error_has_its_own_status() {
        let cases = [
            (QpdfError::Unavailable, ServiceStatus::LibraryUnavailable),
            (
                QpdfError::InvalidArgument("x"),
                ServiceStatus::InvalidRequest,
            ),
            (QpdfError::Failed, ServiceStatus::TransformFailed),
            (QpdfError::OutsideDocument, ServiceStatus::OutsideDocument),
            (QpdfError::OutputTooLarge, ServiceStatus::OutputTooLarge),
            (QpdfError::NotVerified, ServiceStatus::NotVerified),
        ];
        for (error, expected) in cases {
            assert_eq!(status(error), expected);
        }
    }

    #[cfg(not(paperwarden_qpdf))]
    #[test]
    fn without_qpdf_the_service_reports_it() {
        let spec = Transform::Rewrite.encode().unwrap();
        let status = transform_job(
            &b"%PDF-1.7"[..],
            std::io::sink(),
            &spec,
            &bounds(),
            Instant::now() + Duration::from_secs(10),
        );
        assert_eq!(status, ServiceStatus::LibraryUnavailable);
    }
}
