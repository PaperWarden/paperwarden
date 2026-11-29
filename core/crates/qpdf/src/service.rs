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

use crate::{merge_bytes, transform_bytes, Outcome, QpdfError, Transform, MAX_SPEC_BYTES};
use paperwarden_core::runner::MAX_INPUTS;
use paperwarden_service::{read_bounded, Capped};
pub use paperwarden_service::{JobBounds, ServiceStatus};
use std::fs::File;
use std::io::{Read, Write};
use std::time::Instant;

/// Confines this process within `bounds`, then runs the transform read from
/// `spec` on the PDF read from `input`, writing the result to `output`.
///
/// Call it only in the service process: it sets process-wide limits that
/// cannot be undone, and the watchdog kills the process at the time limit.
pub fn serve(input: File, output: File, spec: File, bounds: &JobBounds) -> ServiceStatus {
    if !bounds.is_valid() {
        return ServiceStatus::InvalidRequest;
    }
    // At most MAX_SPEC_BYTES, read before anything else.
    let spec = match read_bounded(spec, MAX_SPEC_BYTES as u64) {
        Ok(Some(spec)) => Spec(spec),
        Ok(None) | Err(_) => return ServiceStatus::InvalidRequest,
    };
    serve_many(vec![input], output, &spec.0, bounds)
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
    let result = if merging {
        let slices: Vec<&[u8]> = documents.iter().map(Vec::as_slice).collect();
        merge_bytes(&slices, bounds.max_output_bytes)
    } else {
        let first = documents.first().map(Vec::as_slice).unwrap_or_default();
        transform_bytes(first, &transform, bounds.max_output_bytes)
    };
    let transformed = match result {
        Ok(transformed) => transformed,
        Err(error) => return status(error),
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
