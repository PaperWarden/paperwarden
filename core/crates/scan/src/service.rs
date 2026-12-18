//! Scan correction in the disposable, confined service process (#117).
//!
//! A photo is attacker-controlled input like any document, so on Android the
//! app never decodes it: like rendering and OCR, scanning runs in the service
//! declared with `android:isolatedProcess` (no permissions, no network, no
//! access to the app's files). It is handed the photo and the job's output
//! as file descriptors and calls [`serve`], which:
//!
//! 1. confines the process (watchdog at the time limit, memory ceiling)
//!    before reading anything;
//! 2. decodes the photo in safe Rust (PNG, or JPEG turned upright by its
//!    orientation tag) and shrinks it to at most [`MAX_PHOTO_SIDE`] pixels a
//!    side;
//! 3. corrects it ([`scan_page`]) and writes the page as a one-page PDF
//!    ([`write_page_pdf`]), within the output limit.
//!
//! For Images to PDF (#121, [`ScanMode::Keep`]) step 2 decodes the photo in
//! colour ([`Photo`]) and step 3 writes it as it is on the chosen page
//! ([`write_photo_pdf`]), with no correction.
//!
//! For Convert (#126, [`ScanMode::Convert`]) step 2 decodes the photo the
//! same way and shrinks it only if asked, and step 3 writes it back out as a
//! PNG or JPEG file ([`Photo::write_as`]).
//!
//! The app checks the PDF with its own pre-check before keeping it, and an
//! image's structure before saving it.

use std::fs::File;
use std::io::{self, Read, Write};

use paperwarden_ocr::{GrayImage, OcrError};
use paperwarden_service::{read_bounded, Capped};
pub use paperwarden_service::{JobBounds, ServiceStatus};
use std::time::Duration;

use crate::pdf::{write_page_pdf, write_photo_pdf, Layout};
use crate::photo::{ImageFormat, Photo};
use crate::{correct, enhance, rotate, skew_angle, whiten, Gray, ScanError};

/// The longest side a photo is corrected at. A 12-megapixel phone photo
/// (4032 x 3024) is kept whole; larger ones are halved or more, which still
/// leaves a filled frame at over 300 pixels per inch of A4.
pub const MAX_PHOTO_SIDE: u32 = 4096;

/// What to make of the photo.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum ScanMode {
    /// Find, flatten, straighten and whiten the page in it (Scan, #117).
    Correct,
    /// Keep the picture as it is, on a `Layout` page (Images to PDF, #121).
    Keep(Layout),
    /// Write the picture as a `format` file, no side longer than `max_side`
    /// pixels, or as large as it is for 0 (Convert, #126).
    Convert {
        /// The file to write.
        format: ImageFormat,
        /// The longest side allowed; 0 keeps the size.
        max_side: u32,
    },
}

/// The longest side [`ScanMode::Convert`] may be asked for: a JPEG's.
pub const MAX_CONVERT_SIDE: u32 = 65_535;

impl ScanMode {
    /// The mode for a code from the app: 0 correct; 1, 2 and 3 keep the
    /// picture on a page the shape of the image, A4 or Letter. For Convert
    /// the low byte is 4 (PNG) or 5 (JPEG) and the bits above it the longest
    /// side, up to [`MAX_CONVERT_SIDE`]. `None` for any other code.
    pub fn from_code(code: i32) -> Option<Self> {
        match code {
            0 => Some(Self::Correct),
            1 => Some(Self::Keep(Layout::Fit)),
            2 => Some(Self::Keep(Layout::A4)),
            3 => Some(Self::Keep(Layout::LETTER)),
            _ => {
                let max_side = u32::try_from(code >> 8).ok()?;
                let format = match code & 0xff {
                    4 => ImageFormat::Png,
                    5 => ImageFormat::Jpeg,
                    _ => return None,
                };
                (max_side <= MAX_CONVERT_SIDE).then_some(Self::Convert { format, max_side })
            }
        }
    }
}

/// What the app asks the service to do.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ScanRequest {
    /// The job's input limit; the staged photo never exceeds it.
    pub max_input_bytes: u64,
    /// The job's output limit.
    pub max_output_bytes: u64,
    /// The time left in the job.
    pub time_limit: Duration,
    /// Memory the job may use above the service's starting size.
    pub memory_budget: u64,
    /// What to make of the photo.
    pub mode: ScanMode,
}

impl ScanRequest {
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

/// Confines this process, then corrects the photo read from `input` and
/// writes it to `output` as a one-page PDF.
///
/// Call it only in the service process: it sets process-wide limits that
/// cannot be undone, and the watchdog kills the process at the time limit.
pub fn serve(input: File, output: File, request: &ScanRequest) -> ServiceStatus {
    paperwarden_service::run_confined(&request.bounds(), |_deadline| {
        scan_into(input, output, request)
    })
}

fn scan_into(input: impl Read, output: impl Write, request: &ScanRequest) -> ServiceStatus {
    let bytes = match read_bounded(input, request.max_input_bytes) {
        Ok(Some(bytes)) => bytes,
        Ok(None) => return ServiceStatus::InputTooLarge,
        Err(_) => return ServiceStatus::Unreadable,
    };
    match request.mode {
        ScanMode::Keep(layout) => return keep_into(&bytes, layout, output, request),
        ScanMode::Convert { format, max_side } => {
            return convert_into(&bytes, format, max_side, output, request)
        }
        ScanMode::Correct => {}
    }
    let photo = match GrayImage::from_image(&bytes) {
        Ok(image) => image.fit_within(MAX_PHOTO_SIDE),
        Err(OcrError::ImageTooLarge) => return ServiceStatus::InputTooLarge,
        Err(_) => return ServiceStatus::OpenFailed,
    };
    drop(bytes);
    let page = Gray::new(photo.width(), photo.height(), photo.pixels().to_vec())
        .and_then(|photo| scan_page(&photo));
    let page = match page {
        Ok(page) => page,
        Err(ScanError::TooLarge) => return ServiceStatus::InputTooLarge,
        Err(_) => return ServiceStatus::OpenFailed,
    };
    let mut output = Capped::new(output, request.max_output_bytes);
    match write_page_pdf(&page, &mut output) {
        Ok(()) => ServiceStatus::Scanned,
        Err(error) if error.kind() == io::ErrorKind::FileTooLarge => ServiceStatus::OutputTooLarge,
        Err(_) => ServiceStatus::WriteFailed,
    }
}

/// Writes the photo in `bytes` as it is, on a `layout` page.
fn keep_into(
    bytes: &[u8],
    layout: Layout,
    output: impl Write,
    request: &ScanRequest,
) -> ServiceStatus {
    let photo = match Photo::decode(bytes) {
        Ok(photo) => photo.fit_within(MAX_PHOTO_SIDE),
        Err(ScanError::TooLarge) => return ServiceStatus::InputTooLarge,
        Err(_) => return ServiceStatus::OpenFailed,
    };
    let mut output = Capped::new(output, request.max_output_bytes);
    match write_photo_pdf(photo, layout, &mut output) {
        Ok(()) => ServiceStatus::Scanned,
        Err(error) if error.kind() == io::ErrorKind::FileTooLarge => ServiceStatus::OutputTooLarge,
        Err(error) if error.kind() == io::ErrorKind::InvalidData => ServiceStatus::OpenFailed,
        Err(_) => ServiceStatus::WriteFailed,
    }
}

/// Writes the photo in `bytes` as a `format` file, shrunk to `max_side` if
/// that is not 0.
fn convert_into(
    bytes: &[u8],
    format: ImageFormat,
    max_side: u32,
    output: impl Write,
    request: &ScanRequest,
) -> ServiceStatus {
    let photo = match Photo::decode(bytes) {
        Ok(photo) => photo.fit_within(max_side),
        Err(ScanError::TooLarge) => return ServiceStatus::InputTooLarge,
        Err(_) => return ServiceStatus::OpenFailed,
    };
    let mut output = Capped::new(output, request.max_output_bytes);
    match photo.write_as(format, &mut output) {
        Ok(()) => ServiceStatus::Scanned,
        Err(error) if error.kind() == io::ErrorKind::FileTooLarge => ServiceStatus::OutputTooLarge,
        Err(error) if error.kind() == io::ErrorKind::InvalidData => ServiceStatus::OpenFailed,
        Err(_) => ServiceStatus::WriteFailed,
    }
}

/// The page to save from `photo`: found, flattened, straightened, evenly lit
/// and with white paper ([`correct`], [`whiten`]).
///
/// When no page stands out from its background (white paper on a white
/// table, or a page that fills the frame edge to edge), the whole photo is
/// kept, still straightened, lit evenly and whitened: a usable page rather
/// than an error.
///
/// # Errors
///
/// As [`rectify`](crate::rectify), apart from [`ScanError::NoPage`].
pub fn scan_page(photo: &Gray) -> Result<Gray, ScanError> {
    let page = match correct(photo) {
        Ok(corrected) => corrected.page,
        Err(ScanError::NoPage) => enhance(&rotate(photo, skew_angle(photo, 10.0))),
        Err(error) => return Err(error),
    };
    Ok(whiten(&page))
}

#[cfg(test)]
#[allow(clippy::unwrap_used, reason = "test code")]
mod tests {
    use super::*;

    fn request() -> ScanRequest {
        ScanRequest {
            max_input_bytes: 1 << 20,
            max_output_bytes: 1 << 20,
            time_limit: Duration::from_secs(30),
            memory_budget: 256 << 20,
            mode: ScanMode::Correct,
        }
    }

    /// A PNG of `width` x `height` grey pixels from `pixel(x, y)`.
    fn png(width: u32, height: u32, pixel: impl Fn(u32, u32) -> u8) -> Vec<u8> {
        let mut bytes = Vec::new();
        let mut encoder = png::Encoder::new(&mut bytes, width, height);
        encoder.set_color(png::ColorType::Grayscale);
        encoder.set_depth(png::BitDepth::Eight);
        let data: Vec<u8> = (0..height)
            .flat_map(|y| (0..width).map(move |x| (x, y)))
            .map(|(x, y)| pixel(x, y))
            .collect();
        let mut writer = encoder.write_header().unwrap();
        writer.write_image_data(&data).unwrap();
        writer.finish().unwrap();
        bytes
    }

    /// A light page with dark lines on a dark desk.
    fn desk_photo(x: u32, y: u32) -> u8 {
        let on_page = (60..540).contains(&x) && (50..750).contains(&y);
        if !on_page {
            40
        } else if (y / 12) % 3 == 1 && (100..500).contains(&x) {
            30
        } else {
            225
        }
    }

    #[test]
    fn a_photo_becomes_a_one_page_pdf() {
        let photo = png(600, 800, desk_photo);
        let mut output = Vec::new();
        let status = scan_into(&photo[..], &mut output, &request());
        assert_eq!(status, ServiceStatus::Scanned);
        assert!(output.starts_with(b"%PDF-1.4\n"));
        assert!(output.ends_with(b"%%EOF\n"));
        let text = String::from_utf8_lossy(&output);
        assert!(text.contains("/Count 1"));
        // The desk is cropped away: the page is about 480 x 700.
        let width = text.split("/Width ").nth(1).unwrap();
        let width: u32 = width.split(' ').next().unwrap().parse().unwrap();
        assert!((440..=520).contains(&width), "width {width}");
    }

    #[test]
    fn a_photo_with_no_page_to_find_is_kept_whole() {
        // All paper, no desk: nothing stands out.
        let photo = png(300, 400, |_, y| if (y / 10) % 3 == 1 { 30 } else { 230 });
        let mut output = Vec::new();
        assert_eq!(
            scan_into(&photo[..], &mut output, &request()),
            ServiceStatus::Scanned
        );
        assert!(String::from_utf8_lossy(&output).contains("/Width 300 /Height 400"));
    }

    #[test]
    fn a_kept_photo_is_neither_cropped_nor_corrected() {
        let photo = png(600, 800, desk_photo);
        for (code, media_box) in [
            (1, "/MediaBox [0 0 631.42 841.89]"),
            (2, "/MediaBox [0 0 595.28 841.89]"),
            (3, "/MediaBox [0 0 612.00 792.00]"),
        ] {
            let keep = ScanRequest {
                mode: ScanMode::from_code(code).unwrap(),
                ..request()
            };
            let mut output = Vec::new();
            assert_eq!(
                scan_into(&photo[..], &mut output, &keep),
                ServiceStatus::Scanned
            );
            let text = String::from_utf8_lossy(&output);
            // The whole frame, desk included, as the PNG it was.
            assert!(text.contains("/Width 600 /Height 800"), "{code}");
            assert!(
                text.contains("/FlateDecode") && text.contains(media_box),
                "{code}"
            );
        }
        assert_eq!(ScanMode::from_code(0), Some(ScanMode::Correct));
        assert_eq!(ScanMode::from_code(6), None);
        assert_eq!(ScanMode::from_code(-1), None);
        assert_eq!(ScanMode::from_code(-252), None);
        assert_eq!(ScanMode::from_code((65_536 << 8) | 4), None);
        let keep = ScanRequest {
            mode: ScanMode::Keep(Layout::Fit),
            ..request()
        };
        let mut output = Vec::new();
        assert_eq!(
            scan_into(&b"GIF89a"[..], &mut output, &keep),
            ServiceStatus::OpenFailed
        );
        assert!(output.is_empty());
    }

    #[test]
    fn what_is_not_an_image_is_refused() {
        let mut output = Vec::new();
        let status = scan_into(&b"%PDF-1.7 not an image"[..], &mut output, &request());
        assert_eq!(status, ServiceStatus::OpenFailed);
        assert!(output.is_empty());
    }

    #[test]
    fn limits_are_kept() {
        let large = vec![0u8; 2 << 20];
        assert_eq!(
            scan_into(&large[..], Vec::new(), &request()),
            ServiceStatus::InputTooLarge
        );
        let photo = png(600, 800, desk_photo);
        let tight = ScanRequest {
            max_output_bytes: 100,
            ..request()
        };
        assert_eq!(
            scan_into(&photo[..], Vec::new(), &tight),
            ServiceStatus::OutputTooLarge
        );
    }

    fn convert(format: ImageFormat, max_side: u32) -> ScanRequest {
        ScanRequest {
            mode: ScanMode::Convert { format, max_side },
            ..request()
        }
    }

    fn converted(bytes: &[u8], request: &ScanRequest) -> Vec<u8> {
        let mut output = Vec::new();
        assert_eq!(
            scan_into(bytes, &mut output, request),
            ServiceStatus::Scanned
        );
        output
    }

    #[test]
    fn convert_codes_carry_the_format_and_the_longest_side() {
        for (code, mode) in [
            (4, (ImageFormat::Png, 0)),
            (5, (ImageFormat::Jpeg, 0)),
            ((2048 << 8) | 4, (ImageFormat::Png, 2048)),
            ((65_535 << 8) | 5, (ImageFormat::Jpeg, 65_535)),
        ] {
            assert_eq!(
                ScanMode::from_code(code),
                Some(ScanMode::Convert {
                    format: mode.0,
                    max_side: mode.1
                }),
                "{code}"
            );
        }
        assert_eq!(ScanMode::from_code((2048 << 8) | 3), None);
    }

    #[test]
    fn a_png_converted_to_png_keeps_every_pixel() {
        let photo = png(60, 40, |x, y| u8::try_from((x * 4 + y) % 256).unwrap());
        let output = converted(&photo, &convert(ImageFormat::Png, 0));
        let back = Photo::decode(&output).unwrap();
        assert_eq!(
            (back.width(), back.height(), back.components()),
            (60, 40, 1)
        );
        assert_eq!(back.pixels(), Photo::decode(&photo).unwrap().pixels());
    }

    #[test]
    fn a_png_becomes_a_jpeg_of_the_same_size_and_can_be_shrunk() {
        let photo = png(600, 800, desk_photo);
        let output = converted(&photo, &convert(ImageFormat::Jpeg, 0));
        assert!(output.starts_with(&[0xff, 0xd8, 0xff]) && output.ends_with(&[0xff, 0xd9]));
        let back = Photo::decode(&output).unwrap();
        assert_eq!((back.width(), back.height()), (600, 800));
        // Close to the original: JPEG is lossy, not wrong.
        let near = back
            .pixels()
            .iter()
            .zip(Photo::decode(&photo).unwrap().pixels())
            .filter(|(a, b)| a.abs_diff(**b) < 24)
            .count();
        assert!(near * 100 > back.pixels().len() * 95, "{near}");

        // No side past the longest asked for.
        let small = Photo::decode(&converted(&photo, &convert(ImageFormat::Png, 300))).unwrap();
        assert!(small.width().max(small.height()) <= 300);
        assert_eq!((small.width(), small.height()), (200, 266));
    }

    #[test]
    fn a_converted_jpeg_is_upright_and_keeps_no_metadata() {
        // A 4 x 2 colour photo, taken turned: EXIF orientation 6.
        let rgb: Vec<u8> = (0..8).flat_map(|i| [i * 30, 200, 40]).collect();
        let mut exif = b"II*\0\x08\0\0\0\x01\0".to_vec();
        exif.extend_from_slice(&[0x12, 0x01, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0, 0, 0, 0, 0]);
        let mut photo = Vec::new();
        let mut encoder = jpeg_encoder::Encoder::new(&mut photo, 95);
        encoder
            .add_app_segment(1, [b"Exif\0\0".as_slice(), &exif].concat())
            .unwrap();
        encoder
            .add_app_segment(13, b"GPS 51.5N private place".to_vec())
            .unwrap();
        encoder
            .encode(&rgb, 4, 2, jpeg_encoder::ColorType::Rgb)
            .unwrap();
        assert!(String::from_utf8_lossy(&photo).contains("private place"));

        for format in [ImageFormat::Png, ImageFormat::Jpeg] {
            let output = converted(&photo, &convert(format, 0));
            assert!(!String::from_utf8_lossy(&output).contains("private place"));
            assert!(!output.windows(4).any(|w| w == b"Exif"));
            let back = Photo::decode(&output).unwrap();
            assert_eq!((back.width(), back.height(), back.components()), (2, 4, 3));
        }
    }

    #[test]
    fn what_cannot_be_converted_is_refused() {
        let mut output = Vec::new();
        for bytes in [&b"GIF89a"[..], b"%PDF-1.7", b"\x89PNG\r\n\x1a\nbroken"] {
            assert_eq!(
                scan_into(bytes, &mut output, &convert(ImageFormat::Png, 0)),
                ServiceStatus::OpenFailed
            );
        }
        assert!(output.is_empty());
        let tight = ScanRequest {
            max_output_bytes: 100,
            ..convert(ImageFormat::Png, 0)
        };
        assert_eq!(
            scan_into(&png(600, 800, desk_photo)[..], Vec::new(), &tight),
            ServiceStatus::OutputTooLarge
        );
    }
}
