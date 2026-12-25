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

use crate::{write_ppm, PageImage, PdfEngine, PdfError, MAX_RENDER_PIXELS};
use paperwarden_service::{read_bounded, Capped};
pub use paperwarden_service::{
    JobBounds, ServiceStatus, DEFAULT_MEMORY_BUDGET, MAX_MEMORY_BUDGET, MAX_TIME_LIMIT,
    MIN_MEMORY_BUDGET, WATCHDOG_GRACE,
};
use std::fs::File;
use std::io::{self, Read, Write};
use std::path::Path;
use std::time::{Duration, Instant};

/// The most bytes of a page's text the service returns (#88): enough for a
/// dense page, bounded so a hostile one cannot fill the answer.
pub const MAX_PAGE_TEXT_BYTES: usize = 64 << 10;

/// The service's answer to a render starts with this, and its version.
const RENDERED_MAGIC: &[u8; 4] = b"PWR1";

/// A rendered page as the service answers it (#88): the document's page
/// count and the page's text, then the page as a PPM image.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct RenderedPage<'a> {
    /// Pages in the document.
    pub page_count: u32,
    /// The page's text, for screen readers, at most
    /// [`MAX_PAGE_TEXT_BYTES`].
    pub text: &'a str,
    /// The page as a binary PPM (`P6`).
    pub ppm: &'a [u8],
}

/// Writes the service's answer: a 4-byte tag, the page count and the text's
/// length (`u32`, little-endian), the text, then the image as a PPM.
///
/// # Errors
///
/// Any error from `output`, or [`io::ErrorKind::InvalidInput`] for text over
/// [`MAX_PAGE_TEXT_BYTES`].
pub fn write_rendered(
    output: &mut impl Write,
    page_count: u32,
    text: &str,
    image: &PageImage,
) -> io::Result<()> {
    let text_len = u32::try_from(text.len())
        .ok()
        .filter(|&len| len as usize <= MAX_PAGE_TEXT_BYTES)
        .ok_or_else(|| io::Error::from(io::ErrorKind::InvalidInput))?;
    output.write_all(RENDERED_MAGIC)?;
    output.write_all(&page_count.to_le_bytes())?;
    output.write_all(&text_len.to_le_bytes())?;
    output.write_all(text.as_bytes())?;
    write_ppm(image, output)
}

/// Reads an answer written by [`write_rendered`]; `None` for anything else:
/// another tag, no pages, too much text, or text that is not UTF-8. The PPM
/// is checked by the job's verifier, not here.
pub fn split_rendered(bytes: &[u8]) -> Option<RenderedPage<'_>> {
    let rest = bytes.strip_prefix(RENDERED_MAGIC)?;
    let (count, rest) = rest.split_at_checked(4)?;
    let (len, rest) = rest.split_at_checked(4)?;
    let page_count = u32::from_le_bytes(count.try_into().ok()?);
    let len = usize::try_from(u32::from_le_bytes(len.try_into().ok()?)).ok()?;
    if page_count == 0 || len > MAX_PAGE_TEXT_BYTES {
        return None;
    }
    let (text, ppm) = rest.split_at_checked(len)?;
    Some(RenderedPage {
        page_count,
        text: std::str::from_utf8(text).ok()?,
        ppm,
    })
}

/// The longest prefix of `text` within [`MAX_PAGE_TEXT_BYTES`] that ends on
/// a character boundary.
pub fn bounded_text(text: &str) -> &str {
    if text.len() <= MAX_PAGE_TEXT_BYTES {
        return text;
    }
    let mut end = MAX_PAGE_TEXT_BYTES;
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    text.get(..end).unwrap_or_default()
}

/// What the app asks the service to do.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ServiceRequest {
    /// The page to render, from 0 (#88).
    pub page: u32,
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

/// Renders like [`serve`], but in the calling process and without confining
/// it: for iOS, which has no isolated processes (#91, ADR-0007).
///
/// There is no address-space ceiling and no watchdog here. Both are
/// process-wide: the ceiling could not be lifted again and the watchdog
/// kills the process, so on iOS they would hit the app itself. What
/// contains PDFium instead is what runs before and around it:
///
/// - the caller's pre-check (`precheck`, run by the job before this), which
///   refuses what PDFium would decode unbounded, so PDFium only sees
///   documents that passed it;
/// - the request's bounds, checked here: the input is read within its limit,
///   the render box is capped at [`MAX_RENDER_PIXELS`], the output is
///   written within its limit, and the time limit is checked between steps.
///
/// A page that never finishes inside PDFium is not stopped; that is the iOS
/// residual risk ADR-0007 accepts. The request's memory budget is checked
/// for validity but not enforced.
pub fn render_in_process(
    library: &Path,
    input: impl Read,
    output: impl Write,
    request: &ServiceRequest,
) -> ServiceStatus {
    if !request.is_valid() {
        return ServiceStatus::InvalidRequest;
    }
    let deadline = Instant::now() + request.time_limit;
    render(library, input, output, request, deadline)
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
    let page_count = document.page_count();
    if page_count == 0 {
        return ServiceStatus::NoPages;
    }
    if request.page >= page_count {
        return ServiceStatus::OutsideDocument;
    }
    if Instant::now() >= deadline {
        return ServiceStatus::TimedOut;
    }
    let Ok(image) = document.render(request.page, request.max_width, request.max_height) else {
        return ServiceStatus::PageFailed;
    };
    // Text a page has no extractable text for is simply empty.
    let text = document.text(request.page).unwrap_or_default();
    if Instant::now() >= deadline {
        return ServiceStatus::TimedOut;
    }
    let mut output = Capped::new(output, request.max_output_bytes);
    match write_rendered(&mut output, page_count, bounded_text(&text), &image) {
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
            page: 0,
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

    fn image() -> PageImage {
        PageImage {
            width: 2,
            height: 1,
            rgba: vec![255, 0, 0, 255, 0, 0, 255, 255],
        }
    }

    #[test]
    fn the_answer_carries_the_page_count_text_and_image() {
        let mut bytes = Vec::new();
        write_rendered(&mut bytes, 12, "Hello, \u{e9}t\u{e9}", &image()).unwrap();
        let page = split_rendered(&bytes).unwrap();
        assert_eq!(page.page_count, 12);
        assert_eq!(page.text, "Hello, \u{e9}t\u{e9}");
        assert_eq!(page.ppm, b"P6\n2 1\n255\n\xff\x00\x00\x00\x00\xff");
    }

    /// Counts the writes that reach it, each a system call on a real file.
    #[derive(Default)]
    struct Counting {
        bytes: Vec<u8>,
        writes: usize,
    }

    impl Write for Counting {
        fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
            self.writes += 1;
            self.bytes.write(buf)
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    #[test]
    fn a_page_is_written_in_large_pieces_not_pixel_by_pixel() {
        // Not a whole number of pieces, so the last one is short.
        let (width, height) = (500_u32, 401_u32);
        let pixels = (0..width * height).map(u32::to_le_bytes);
        let rgba: Vec<u8> = pixels.clone().flatten().collect();
        let image = PageImage {
            width,
            height,
            rgba,
        };
        let mut output = Counting::default();
        write_ppm(&image, &mut output).unwrap();
        let mut expected = b"P6\n500 401\n255\n".to_vec();
        expected.extend(pixels.flat_map(|[red, green, blue, _]| [red, green, blue]));
        assert!(output.bytes == expected, "the pixels changed");
        assert!(output.writes < 100, "{} writes", output.writes);
    }

    #[test]
    fn a_malformed_answer_is_refused() {
        let mut good = Vec::new();
        write_rendered(&mut good, 3, "abc", &image()).unwrap();
        // Every cut through the header, another tag, no pages, too much
        // text, and text that is not UTF-8.
        for cut in 0..15 {
            assert_eq!(split_rendered(&good[..cut]), None, "cut at {cut}");
        }
        let mut other = good.clone();
        other[3] = b'0';
        let mut no_pages = good.clone();
        no_pages[4..8].copy_from_slice(&0_u32.to_le_bytes());
        let mut too_long = good.clone();
        let over = u32::try_from(MAX_PAGE_TEXT_BYTES + 1).unwrap();
        too_long[8..12].copy_from_slice(&over.to_le_bytes());
        let mut not_utf8 = good.clone();
        not_utf8[12] = 0xff;
        for bad in [other, no_pages, too_long, not_utf8] {
            assert_eq!(split_rendered(&bad), None);
        }
        let long = "x".repeat(MAX_PAGE_TEXT_BYTES + 1);
        assert!(write_rendered(&mut Vec::new(), 1, &long, &image()).is_err());
    }

    #[test]
    fn page_text_is_cut_on_a_character_boundary() {
        let short = "short";
        assert_eq!(bounded_text(short), short);
        // A two-byte character straddling the limit is left out whole.
        let long = format!("{}\u{e9}", "x".repeat(MAX_PAGE_TEXT_BYTES - 1));
        let cut = bounded_text(&long);
        assert_eq!(cut.len(), MAX_PAGE_TEXT_BYTES - 1);
        assert!(cut.chars().all(|c| c == 'x'));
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

    #[test]
    fn in_process_rendering_checks_the_request_and_the_input_before_pdfium() {
        let invalid = ServiceRequest {
            max_width: 4097,
            max_height: 4096,
            ..request()
        };
        assert_eq!(
            render_in_process(Path::new("unused"), &b"%PDF-"[..], io::sink(), &invalid),
            ServiceStatus::InvalidRequest
        );
        // An input over its limit is refused while reading, before PDFium
        // would be loaded.
        let small = ServiceRequest {
            max_input_bytes: 4,
            ..request()
        };
        assert_eq!(
            render_in_process(Path::new("unused"), &b"%PDF-1.7"[..], io::sink(), &small),
            ServiceStatus::InputTooLarge
        );
    }

    #[test]
    fn in_process_rendering_never_confines_and_serves_many_jobs() {
        // Unlike `serve`, nothing process-wide is set: every call gets as far
        // as loading the library, and none is refused as already used.
        let missing = Path::new("no-such-pdfium-library");
        for _ in 0..3 {
            let status = render_in_process(missing, &b"%PDF-"[..], io::sink(), &request());
            assert_ne!(status, ServiceStatus::AlreadyUsed);
            assert_ne!(status, ServiceStatus::Unconfined);
        }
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
