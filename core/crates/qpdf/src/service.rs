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

use crate::{transform_bytes, Outcome, QpdfError, Transform, MAX_SPEC_BYTES};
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
    paperwarden_service::run_confined(bounds, |deadline| {
        transform_job(&input, &output, &spec.0, bounds, deadline)
    })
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
    let Some(transform) = Transform::decode(spec) else {
        return ServiceStatus::InvalidRequest;
    };
    let bytes = match read_bounded(input, bounds.max_input_bytes) {
        Ok(Some(bytes)) => bytes,
        Ok(None) => return ServiceStatus::InputTooLarge,
        Err(_) => return ServiceStatus::Unreadable,
    };
    let transformed = match transform_bytes(&bytes, &transform, bounds.max_output_bytes) {
        Ok(transformed) => transformed,
        Err(error) => return status(error),
    };
    drop(bytes);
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
