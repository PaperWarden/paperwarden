//! PDFium as the qpdf service's way to draw pages, for Redact (roadmap
//! phase 9).
//!
//! Both engines live in the isolated service process: this only adapts
//! [`paperwarden_pdf::Document`] to [`paperwarden_qpdf::service::Pages`]. It
//! runs in the service, after the process is confined; the app process never
//! loads PDFium.

use std::path::Path;

use paperwarden_pdf::{Document, PdfEngine, PdfError};
use paperwarden_qpdf::service::{Pages, ServiceStatus};
use paperwarden_qpdf::Drawing;

/// A PDF open in PDFium.
struct PdfiumPages<'a>(Document<'a>);

impl Pages for PdfiumPages<'_> {
    fn count(&self) -> u32 {
        self.0.page_count()
    }

    fn size(&mut self, index: u32) -> Option<(f64, f64)> {
        let (width, height) = self.0.page_size(index).ok()?;
        Some((f64::from(width), f64::from(height)))
    }

    fn draw(&mut self, index: u32, max_side: u32) -> Option<Drawing> {
        // The page is fitted to a square, so its longer side is `max_side`.
        let image = self.0.render(index, max_side, max_side).ok()?;
        Some(Drawing {
            width_pt: 0.0,
            height_pt: 0.0,
            width: image.width,
            height: image.height,
            rgba: image.rgba,
        })
    }

    fn text(&mut self, index: u32) -> Option<String> {
        self.0.text(index).ok()
    }
}

/// Opens `bytes` with the PDFium library at `library`.
///
/// # Errors
///
/// [`ServiceStatus::LibraryUnavailable`] if PDFium cannot be loaded,
/// [`ServiceStatus::TooManyPages`] or [`ServiceStatus::OpenFailed`] for a
/// document it will not open.
#[cfg_attr(
    not(target_os = "android"),
    allow(dead_code, reason = "only the Android service draws pages")
)]
pub(crate) fn open<'b>(
    library: &Path,
    bytes: &'b [u8],
) -> Result<Box<dyn Pages + 'b>, ServiceStatus> {
    let engine = PdfEngine::load(library).map_err(|_| ServiceStatus::LibraryUnavailable)?;
    match engine.open(bytes) {
        Ok(document) => Ok(Box::new(PdfiumPages(document))),
        Err(PdfError::TooManyPages(_)) => Err(ServiceStatus::TooManyPages),
        Err(_) => Err(ServiceStatus::OpenFailed),
    }
}
