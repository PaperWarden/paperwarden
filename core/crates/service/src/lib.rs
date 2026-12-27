//! Confinement for native engines in a disposable service process (#59, #80;
//! ADR-0007, ADR-0008).
//!
//! On Android, PDFium and qpdf never run in the app process. A service
//! declared with `android:isolatedProcess` (no permissions, no network, no
//! access to the app's files) is handed the staged input and the job's output
//! as file descriptors, and runs one job through [`run_confined`], which:
//!
//! 1. starts a watchdog that kills the process at the time limit, so work
//!    that never finishes cannot hold the job;
//! 2. caps the process's address space at its current size plus a memory
//!    budget, so an allocation the engine cannot bound fails instead of
//!    growing;
//! 3. runs the job, which reads at most [`JobBounds::max_input_bytes`]
//!    ([`read_bounded`]) and writes at most [`JobBounds::max_output_bytes`]
//!    ([`Capped`]).
//!
//! Neither limit can be lifted again and a native engine cannot be unloaded,
//! so one process serves one job, whichever engine it uses: a second call is
//! refused, and the app discards the process after each job.

use std::io::{self, Read, Write};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

/// Memory a job may use above the service's size when it starts: 512 MiB.
pub const DEFAULT_MEMORY_BUDGET: u64 = 512 << 20;
/// Smallest memory budget a request may ask for.
pub const MIN_MEMORY_BUDGET: u64 = 1 << 20;
/// Largest memory budget a request may ask for: 2 GiB.
pub const MAX_MEMORY_BUDGET: u64 = 2 << 30;
/// Longest time limit a request may ask for.
pub const MAX_TIME_LIMIT: Duration = Duration::from_secs(600);
/// How long after the time limit the watchdog kills the process, so a job
/// that stops in time at a checkpoint can still report it.
pub const WATCHDOG_GRACE: Duration = Duration::from_millis(500);

/// The bounds every service job runs under.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct JobBounds {
    /// The job's input limit; the staged copy never exceeds it.
    pub max_input_bytes: u64,
    /// The job's output limit.
    pub max_output_bytes: u64,
    /// The time left in the job.
    pub time_limit: Duration,
    /// Memory the job may use above the service's starting size.
    pub memory_budget: u64,
}

impl JobBounds {
    /// Whether every field is inside its documented bounds.
    pub fn is_valid(&self) -> bool {
        self.max_input_bytes > 0
            && self.max_output_bytes > 0
            && self.time_limit > Duration::ZERO
            && self.time_limit <= MAX_TIME_LIMIT
            && (MIN_MEMORY_BUDGET..=MAX_MEMORY_BUDGET).contains(&self.memory_budget)
    }
}

/// How a service job ended. The numeric codes cross the JNI and Binder
/// boundaries and must not change.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ServiceStatus {
    /// The first page was written to the output.
    Rendered,
    /// A request field was out of bounds.
    InvalidRequest,
    /// This process already served a job.
    AlreadyUsed,
    /// The time limit or memory ceiling could not be set, so nothing ran.
    Unconfined,
    /// The engine could not be loaded or set up.
    LibraryUnavailable,
    /// The input could not be read.
    Unreadable,
    /// The input exceeds the job's input limit.
    InputTooLarge,
    /// The engine could not open the document.
    OpenFailed,
    /// The document has no pages.
    NoPages,
    /// The document has more pages than the engine accepts.
    TooManyPages,
    /// A page could not be rendered.
    PageFailed,
    /// The result would exceed the job's output limit.
    OutputTooLarge,
    /// The output could not be written.
    WriteFailed,
    /// The time limit passed.
    TimedOut,
    /// The transformed PDF was written to the output.
    Transformed,
    /// The transformed PDF was written, and the engine repaired the input.
    TransformedRepaired,
    /// The page range reaches outside the document.
    OutsideDocument,
    /// The engine produced a result that did not reopen as expected.
    NotVerified,
    /// The engine could not transform the document.
    TransformFailed,
    /// Text was recognised and written to the output (#116).
    Recognized,
    /// A photographed page was corrected and written as a PDF (#117).
    Scanned,
    /// The document's text was searched and the finds were written.
    Searched,
}

const STATUSES: [ServiceStatus; 22] = [
    ServiceStatus::Rendered,
    ServiceStatus::InvalidRequest,
    ServiceStatus::AlreadyUsed,
    ServiceStatus::Unconfined,
    ServiceStatus::LibraryUnavailable,
    ServiceStatus::Unreadable,
    ServiceStatus::InputTooLarge,
    ServiceStatus::OpenFailed,
    ServiceStatus::NoPages,
    ServiceStatus::TooManyPages,
    ServiceStatus::PageFailed,
    ServiceStatus::OutputTooLarge,
    ServiceStatus::WriteFailed,
    ServiceStatus::TimedOut,
    ServiceStatus::Transformed,
    ServiceStatus::TransformedRepaired,
    ServiceStatus::OutsideDocument,
    ServiceStatus::NotVerified,
    ServiceStatus::TransformFailed,
    ServiceStatus::Recognized,
    ServiceStatus::Scanned,
    ServiceStatus::Searched,
];

impl ServiceStatus {
    /// The status's stable code.
    pub fn code(self) -> i32 {
        match self {
            Self::Rendered => 0,
            Self::InvalidRequest => 1,
            Self::AlreadyUsed => 2,
            Self::Unconfined => 3,
            Self::LibraryUnavailable => 4,
            Self::Unreadable => 5,
            Self::InputTooLarge => 6,
            Self::OpenFailed => 7,
            Self::NoPages => 8,
            Self::TooManyPages => 9,
            Self::PageFailed => 10,
            Self::OutputTooLarge => 11,
            Self::WriteFailed => 12,
            Self::TimedOut => 13,
            Self::Transformed => 14,
            Self::TransformedRepaired => 15,
            Self::OutsideDocument => 16,
            Self::NotVerified => 17,
            Self::TransformFailed => 18,
            Self::Recognized => 19,
            Self::Scanned => 20,
            Self::Searched => 21,
        }
    }

    /// The status with `code`, if there is one.
    pub fn from_code(code: i32) -> Option<Self> {
        STATUSES.into_iter().find(|status| status.code() == code)
    }
}

static USED: AtomicBool = AtomicBool::new(false);

/// Confines this process within `bounds`, then runs `job` with the job's
/// deadline.
///
/// Call it only in the service process: it sets process-wide limits that
/// cannot be undone, and the watchdog kills the process at the time limit.
/// Only the first call in a process runs; later ones are
/// [`ServiceStatus::AlreadyUsed`].
pub fn run_confined(
    bounds: &JobBounds,
    job: impl FnOnce(Instant) -> ServiceStatus,
) -> ServiceStatus {
    run_confined_with(bounds, confine, job)
}

/// [`run_confined`] with the confinement step supplied, so tests never
/// confine the test process. Not for production use.
pub fn run_confined_with(
    bounds: &JobBounds,
    confine: impl FnOnce(&JobBounds) -> io::Result<()>,
    job: impl FnOnce(Instant) -> ServiceStatus,
) -> ServiceStatus {
    if !bounds.is_valid() {
        return ServiceStatus::InvalidRequest;
    }
    if USED.swap(true, Ordering::SeqCst) {
        return ServiceStatus::AlreadyUsed;
    }
    let Some(deadline) = Instant::now().checked_add(bounds.time_limit) else {
        return ServiceStatus::InvalidRequest;
    };
    if confine(bounds).is_err() {
        return ServiceStatus::Unconfined;
    }
    job(deadline)
}

/// Reads all of `input`, or `None` if it is longer than `limit`.
///
/// # Errors
///
/// Any error reading `input`.
pub fn read_bounded(input: impl Read, limit: u64) -> io::Result<Option<Vec<u8>>> {
    let mut bytes = Vec::new();
    input
        .take(limit.saturating_add(1))
        .read_to_end(&mut bytes)?;
    Ok((bytes.len() as u64 <= limit).then_some(bytes))
}

/// A writer that fails with [`io::ErrorKind::FileTooLarge`] rather than
/// write more than `left` bytes.
#[derive(Debug)]
pub struct Capped<W> {
    inner: W,
    left: u64,
}

impl<W> Capped<W> {
    /// `inner`, accepting at most `limit` bytes.
    pub fn new(inner: W, limit: u64) -> Self {
        Self { inner, left: limit }
    }
}

impl<W: Write> Write for Capped<W> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let wanted = u64::try_from(buf.len()).unwrap_or(u64::MAX);
        if wanted > self.left {
            return Err(io::Error::from(io::ErrorKind::FileTooLarge));
        }
        let written = self.inner.write(buf)?;
        self.left = self
            .left
            .saturating_sub(u64::try_from(written).unwrap_or(u64::MAX));
        Ok(written)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

/// The `VmSize` line of `/proc/self/status`, in bytes.
#[cfg_attr(not(any(target_os = "android", target_os = "linux")), allow(dead_code))]
fn vm_size(status: &str) -> Option<u64> {
    let line = status.lines().find(|line| line.starts_with("VmSize:"))?;
    let mut fields = line.split_ascii_whitespace().skip(1);
    let kib = fields.next()?.parse::<u64>().ok()?;
    (fields.next() == Some("kB")).then_some(kib.checked_mul(1024)?)
}

#[cfg(any(target_os = "android", target_os = "linux"))]
fn confine(bounds: &JobBounds) -> io::Result<()> {
    use nix::sys::resource::{rlim_t, setrlimit, Resource};
    use nix::sys::signal::{kill, Signal};
    use nix::unistd::Pid;

    // The watchdog's own thread exists before the ceiling is set.
    let wait = bounds.time_limit.saturating_add(WATCHDOG_GRACE);
    std::thread::Builder::new()
        .name("pw-watchdog".to_owned())
        .spawn(move || {
            std::thread::sleep(wait);
            // SIGKILL: no handler, no unwinding, no crash report.
            let _ = kill(Pid::this(), Signal::SIGKILL);
            std::process::abort();
        })?;

    let status = std::fs::read_to_string("/proc/self/status")?;
    let size = vm_size(&status).ok_or_else(|| io::Error::from(io::ErrorKind::InvalidData))?;
    // `rlim_t` is 32 bits on 32-bit Android. A ceiling it cannot hold is an
    // error, never a silent "unlimited", so nothing runs unconfined.
    let ceiling = rlim_t::try_from(size.saturating_add(bounds.memory_budget))
        .map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
    // Soft and hard together: the process cannot raise it again.
    setrlimit(Resource::RLIMIT_AS, ceiling, ceiling).map_err(io::Error::from)
}

#[cfg(not(any(target_os = "android", target_os = "linux")))]
fn confine(_: &JobBounds) -> io::Result<()> {
    // Only Android runs the service; elsewhere nothing may run unconfined.
    Err(io::Error::from(io::ErrorKind::Unsupported))
}

#[cfg(test)]
mod tests {
    use super::*;

    pub(crate) fn bounds() -> JobBounds {
        JobBounds {
            max_input_bytes: 1 << 20,
            max_output_bytes: 64 << 20,
            time_limit: Duration::from_secs(10),
            memory_budget: DEFAULT_MEMORY_BUDGET,
        }
    }

    #[test]
    fn every_status_round_trips_through_its_code() {
        for status in STATUSES {
            assert_eq!(ServiceStatus::from_code(status.code()), Some(status));
        }
        let codes: Vec<_> = STATUSES.iter().map(|status| status.code()).collect();
        assert_eq!(codes, (0..22).collect::<Vec<_>>());
        assert_eq!(ServiceStatus::from_code(22), None);
        assert_eq!(ServiceStatus::from_code(-1), None);
    }

    #[test]
    fn bounds_outside_their_limits_are_invalid() {
        assert!(bounds().is_valid());
        let invalid = [
            JobBounds {
                max_input_bytes: 0,
                ..bounds()
            },
            JobBounds {
                max_output_bytes: 0,
                ..bounds()
            },
            JobBounds {
                time_limit: Duration::ZERO,
                ..bounds()
            },
            JobBounds {
                time_limit: MAX_TIME_LIMIT + Duration::from_millis(1),
                ..bounds()
            },
            JobBounds {
                memory_budget: MIN_MEMORY_BUDGET - 1,
                ..bounds()
            },
            JobBounds {
                memory_budget: MAX_MEMORY_BUDGET + 1,
                ..bounds()
            },
        ];
        for bounds in invalid {
            assert!(!bounds.is_valid(), "{bounds:?}");
        }
    }

    #[test]
    fn invalid_bounds_are_refused_before_anything_is_confined() {
        let invalid = JobBounds {
            max_input_bytes: 0,
            ..bounds()
        };
        let status = run_confined_with(
            &invalid,
            |_| panic!("confined for invalid bounds"),
            |_| panic!("ran a job with invalid bounds"),
        );
        assert_eq!(status, ServiceStatus::InvalidRequest);
    }

    // The only test that gets past validation: one process serves one job.
    #[test]
    fn nothing_runs_unconfined_and_a_process_serves_one_job() {
        let mut confined = 0;
        let status = run_confined_with(
            &bounds(),
            |_| {
                confined += 1;
                Err(io::Error::from(io::ErrorKind::PermissionDenied))
            },
            |_| panic!("ran unconfined"),
        );
        assert_eq!(status, ServiceStatus::Unconfined);
        assert_eq!(confined, 1);

        let status = run_confined_with(
            &bounds(),
            |_| panic!("confined twice"),
            |_| panic!("ran a second job"),
        );
        assert_eq!(status, ServiceStatus::AlreadyUsed);
    }

    #[test]
    fn input_longer_than_the_limit_is_refused() {
        assert_eq!(
            read_bounded(&b"12345"[..], 5).unwrap(),
            Some(b"12345".to_vec())
        );
        assert_eq!(read_bounded(&b"123456"[..], 5).unwrap(), None);
    }

    #[test]
    fn the_output_never_exceeds_its_limit() {
        let mut sink = Vec::new();
        let mut capped = Capped::new(&mut sink, 4);
        capped.write_all(b"1234").unwrap();
        let error = capped.write_all(b"5").unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::FileTooLarge);
        assert_eq!(sink, b"1234");
    }

    #[test]
    fn the_process_size_is_read_from_proc_status() {
        let status = "Name:\tpw\nVmPeak:\t  900 kB\nVmSize:\t  812344 kB\nVmRSS:\t 1 kB\n";
        assert_eq!(vm_size(status), Some(812_344 * 1024));
        assert_eq!(vm_size("VmSize:\t12 MB\n"), None);
        assert_eq!(vm_size("VmSize:\n"), None);
        assert_eq!(vm_size("Name:\tpw\n"), None);
    }

    #[cfg(any(target_os = "android", target_os = "linux"))]
    #[test]
    fn this_platform_reports_its_process_size() {
        let status = std::fs::read_to_string("/proc/self/status").unwrap();
        assert!(vm_size(&status).unwrap() > 0);
    }
}
