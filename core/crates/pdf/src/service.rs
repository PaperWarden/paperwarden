//! PDFium in a disposable, confined process (#59, ADR-0007).
//!
//! PW-010 showed that PDFium inside the app process cannot be held to
//! PaperWarden's bounds: it inflated a Flate bomb in full, and its own output
//! cap is 1 GiB. On Android the app therefore never loads PDFium. A service
//! declared with `android:isolatedProcess` (no permissions, no network, no
//! access to the app's files) is handed the staged input and the job's output
//! as file descriptors and calls [`serve`], which:
//!
//! 1. starts a watchdog that kills the process at the time limit, so a page
//!    that never finishes cannot hold the job;
//! 2. caps the process's address space at its current size plus a memory
//!    budget, so an allocation PDFium cannot bound fails instead of growing;
//! 3. renders like [`RenderProcessor`](crate::RenderProcessor), writing the
//!    first page as a PPM, within the output limit.
//!
//! Neither limit can be lifted again and PDFium cannot be unloaded, so one
//! process serves one job: a second call is refused, and the app discards
//! the process after each job. If PDFium crashes or the watchdog fires, only
//! the service dies; the app's job runner reports a typed error and removes
//! the workspace.
//!
//! PaperWarden's pre-check runs in the app process before the service is
//! started, so the service only sees documents that passed it.

use crate::{render_pages, write_ppm, PdfEngine, PdfError, RenderFailure, MAX_RENDER_PIXELS};
use paperwarden_core::engine::Interruption;
use paperwarden_service::{read_bounded, Capped};
pub use paperwarden_service::{
    JobBounds, ServiceStatus, DEFAULT_MEMORY_BUDGET, MAX_MEMORY_BUDGET, MAX_TIME_LIMIT,
    MIN_MEMORY_BUDGET, WATCHDOG_GRACE,
};
use std::fs::File;
use std::io::{self, Read, Write};
use std::path::Path;
use std::time::{Duration, Instant};

/// What the app asks the service to do.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ServiceRequest {
    /// Render box width in pixels.
    pub max_width: u32,
    /// Render box height in pixels.
    pub max_height: u32,
    /// The job's input limit; the staged copy never exceeds it.
    pub max_input_bytes: u64,
    /// The job's output limit.
    pub max_output_bytes: u64,
    /// The time left in the job.
    pub time_limit: Duration,
    /// Memory the job may use above the service's starting size.
    pub memory_budget: u64,
}

impl ServiceRequest {
    /// Whether every field is inside its documented bounds.
    pub fn is_valid(&self) -> bool {
        self.max_width > 0
            && self.max_height > 0
            && u64::from(self.max_width) * u64::from(self.max_height) <= MAX_RENDER_PIXELS
            && self.bounds().is_valid()
    }

    /// The limits the job runs under.
    pub fn bounds(&self) -> JobBounds {
        JobBounds {
            max_input_bytes: self.max_input_bytes,
            max_output_bytes: self.max_output_bytes,
            time_limit: self.time_limit,
            memory_budget: self.memory_budget,
        }
    }
}

/// Confines this process, then renders the PDF read from `input` into
/// `output` with the PDFium library at `library`.
///
/// Call it only in the service process: it sets process-wide limits that
/// cannot be undone, and the watchdog kills the process at the time limit.
pub fn serve(library: &Path, input: File, output: File, request: &ServiceRequest) -> ServiceStatus {
    if !request.is_valid() {
        return ServiceStatus::InvalidRequest;
    }
    paperwarden_service::run_confined(&request.bounds(), |deadline| {
        render(library, &input, &output, request, deadline)
    })
}

/// [`serve`] with the confinement step supplied, so tests never confine the
/// test process.
#[cfg(test)]
fn serve_with(
    library: &Path,
    input: impl Read,
    output: impl Write,
    request: &ServiceRequest,
    confine: impl FnOnce(&JobBounds) -> io::Result<()>,
) -> ServiceStatus {
    if !request.is_valid() {
        return ServiceStatus::InvalidRequest;
    }
    paperwarden_service::run_confined_with(&request.bounds(), confine, |deadline| {
        render(library, input, output, request, deadline)
    })
}

fn render(
    library: &Path,
    input: impl Read,
    output: impl Write,
    request: &ServiceRequest,
    deadline: Instant,
) -> ServiceStatus {
    let bytes = match read_bounded(input, request.max_input_bytes) {
        Ok(Some(bytes)) => bytes,
        Ok(None) => return ServiceStatus::InputTooLarge,
        Err(_) => return ServiceStatus::Unreadable,
    };
    let Ok(engine) = PdfEngine::load(library) else {
        return ServiceStatus::LibraryUnavailable;
    };
    let document = match engine.open(&bytes) {
        Ok(document) => document,
        Err(PdfError::TooManyPages(_)) => return ServiceStatus::TooManyPages,
        Err(_) => return ServiceStatus::OpenFailed,
    };
    let checkpoint = || {
        if Instant::now() >= deadline {
            Err(Interruption::TimedOut)
        } else {
            Ok(())
        }
    };
    let image = match render_pages(
        &document,
        request.max_width,
        request.max_height,
        checkpoint,
        |_| {},
    ) {
        Ok(image) => image,
        Err(RenderFailure::Interrupted(_)) => return ServiceStatus::TimedOut,
        Err(RenderFailure::NoPages) => return ServiceStatus::NoPages,
        Err(RenderFailure::Pdf(_)) => return ServiceStatus::PageFailed,
    };
    let mut output = Capped::new(output, request.max_output_bytes);
    match write_ppm(&image, &mut output) {
        Ok(()) => ServiceStatus::Rendered,
        Err(error) if error.kind() == io::ErrorKind::FileTooLarge => ServiceStatus::OutputTooLarge,
        Err(_) => ServiceStatus::WriteFailed,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn request() -> ServiceRequest {
        ServiceRequest {
            max_width: 1080,
            max_height: 1920,
            max_input_bytes: 1 << 20,
            max_output_bytes: 64 << 20,
            time_limit: Duration::from_secs(10),
            memory_budget: DEFAULT_MEMORY_BUDGET,
        }
    }

    #[test]
    fn requests_outside_their_bounds_are_invalid() {
        assert!(request().is_valid());
        let invalid = [
            ServiceRequest {
                max_width: 0,
                ..request()
            },
            ServiceRequest {
                max_height: 0,
                ..request()
            },
            ServiceRequest {
                max_width: 4097,
                max_height: 4096,
                ..request()
            },
            ServiceRequest {
                max_input_bytes: 0,
                ..request()
            },
            ServiceRequest {
                max_output_bytes: 0,
                ..request()
            },
            ServiceRequest {
                time_limit: Duration::ZERO,
                ..request()
            },
            ServiceRequest {
                time_limit: MAX_TIME_LIMIT + Duration::from_millis(1),
                ..request()
            },
            ServiceRequest {
                memory_budget: MIN_MEMORY_BUDGET - 1,
                ..request()
            },
            ServiceRequest {
                memory_budget: MAX_MEMORY_BUDGET + 1,
                ..request()
            },
        ];
        for request in invalid {
            assert!(!request.is_valid(), "{request:?}");
        }
    }

    #[test]
    fn an_invalid_request_is_refused_before_anything_is_confined() {
        let invalid = ServiceRequest {
            max_width: 0,
            ..request()
        };
        let status = serve_with(Path::new("unused"), &b""[..], io::sink(), &invalid, |_| {
            panic!("confined for an invalid request")
        });
        assert_eq!(status, ServiceStatus::InvalidRequest);
    }

    // The only test that gets past validation: one process serves one job.
    #[test]
    fn nothing_renders_unconfined_and_a_process_serves_one_job() {
        let mut confined = 0;
        let status = serve_with(
            Path::new("unused"),
            &b""[..],
            io::sink(),
            &request(),
            |_| {
                confined += 1;
                Err(io::Error::from(io::ErrorKind::PermissionDenied))
            },
        );
        assert_eq!(status, ServiceStatus::Unconfined);
        assert_eq!(confined, 1);

        let status = serve_with(
            Path::new("unused"),
            &b""[..],
            io::sink(),
            &request(),
            |_| panic!("confined twice"),
        );
        assert_eq!(status, ServiceStatus::AlreadyUsed);
    }
}
