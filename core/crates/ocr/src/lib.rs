//! Printed-text OCR with Tesseract (feasibility, PW-015).
//!
//! Tesseract 5's LSTM engine, built from pinned source (`build.rs`), with the
//! "fast" integer model for a language loaded from memory. Images are decoded
//! in safe Rust ([`GrayImage::from_png`]) and handed over as 8-bit grey
//! pixels, so no C code parses an image file.
//!
//! - [`recognize`] returns the text and its mean confidence.
//! - [`detect_rotation`] finds which way up a page is: Tesseract's own
//!   orientation detector needs the legacy engine, which is not built, so the
//!   page is recognised at each quarter turn and the most confident wins.
//! - [`write_text_layer`] writes a searchable PDF page that holds only the
//!   recognised text, invisible and positioned over where it was found, for
//!   overlaying on the original page.
//!
//! Every call is bounded: the model's size, the image's pixels, and the time
//! a recognition may take; and it stops when its [`CancellationToken`] is
//! cancelled.

#![cfg_attr(
    not(paperwarden_tesseract),
    allow(dead_code, reason = "without Tesseract only the stubs are used")
)]

pub mod service;

#[cfg(paperwarden_tesseract)]
#[allow(
    unsafe_code,
    reason = "Tesseract's C API; every call is in this module, with SAFETY comments"
)]
mod ffi;

use std::fmt;
use std::io::Cursor;
use std::path::Path;
use std::time::{Duration, Instant};

use paperwarden_core::CancellationToken;

/// The largest model accepted, in bytes. The fast models are 1 to 15 MB.
pub const MAX_MODEL_BYTES: usize = 64 << 20;

/// The most pixels an image may have: an A4 page scanned at 600 dpi is about
/// 35 million.
pub const MAX_IMAGE_PIXELS: u64 = 50_000_000;

/// The longest a language code may be (`chi_tra_vert` is 12).
const MAX_LANGUAGE_BYTES: usize = 16;

/// Why an OCR call failed.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum OcrError {
    /// This build has no Tesseract (`build.rs`).
    Unavailable,
    /// The model is not a usable Tesseract model, or its language code is
    /// malformed.
    InvalidModel,
    /// The image is not a PNG this module decodes.
    InvalidImage,
    /// The image has more than [`MAX_IMAGE_PIXELS`] pixels.
    ImageTooLarge,
    /// The output path is not usable.
    InvalidOutput,
    /// The call's token was cancelled.
    Cancelled,
    /// Recognition ran past its time limit.
    TimedOut,
    /// Tesseract failed.
    Failed,
}

impl fmt::Display for OcrError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::Unavailable => "OCR is not available in this build",
            Self::InvalidModel => "not a usable OCR model",
            Self::InvalidImage => "not an image OCR can read",
            Self::ImageTooLarge => "the image is too large",
            Self::InvalidOutput => "the output path is not usable",
            Self::Cancelled => "cancelled",
            Self::TimedOut => "recognition took too long",
            Self::Failed => "recognition failed",
        })
    }
}

impl std::error::Error for OcrError {}

/// A language model: a `.traineddata` file and its language code.
#[derive(Clone)]
pub struct Model {
    language: String,
    bytes: Vec<u8>,
}

impl Model {
    /// Checks the language code and the model's size and table of contents.
    /// Tesseract validates the rest when it loads it.
    ///
    /// # Errors
    ///
    /// [`OcrError::InvalidModel`] for a malformed code, an oversized model,
    /// or one whose header is not a tessdata table.
    pub fn new(language: &str, bytes: Vec<u8>) -> Result<Self, OcrError> {
        let code_ok = !language.is_empty()
            && language.len() <= MAX_LANGUAGE_BYTES
            && language
                .bytes()
                .all(|byte| byte.is_ascii_lowercase() || byte == b'_');
        // A tessdata file starts with its entry count, a little-endian i32,
        // then one i64 offset per entry.
        let entries = bytes
            .first_chunk::<4>()
            .map(|header| i32::from_le_bytes(*header));
        let header_ok = entries.is_some_and(|count| {
            (1..=64).contains(&count)
                && usize::try_from(count).is_ok_and(|count| bytes.len() > 4 + 8 * count)
        });
        if !code_ok || bytes.len() > MAX_MODEL_BYTES || !header_ok {
            return Err(OcrError::InvalidModel);
        }
        Ok(Self {
            language: language.to_owned(),
            bytes,
        })
    }

    /// The language code.
    pub fn language(&self) -> &str {
        &self.language
    }
}

impl fmt::Debug for Model {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Model")
            .field("language", &self.language)
            .field("bytes", &self.bytes.len())
            .finish()
    }
}

/// An 8-bit greyscale image, one byte per pixel, rows top to bottom.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct GrayImage {
    width: u32,
    height: u32,
    pixels: Vec<u8>,
}

/// A quarter turn, clockwise.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Rotation {
    /// As it is.
    None,
    /// A quarter turn clockwise.
    Clockwise,
    /// Upside down.
    Half,
    /// A quarter turn anticlockwise.
    Anticlockwise,
}

impl Rotation {
    /// All four, starting from none.
    pub const ALL: [Self; 4] = [Self::None, Self::Clockwise, Self::Half, Self::Anticlockwise];
}

impl GrayImage {
    /// An image from raw grey pixels.
    ///
    /// # Errors
    ///
    /// [`OcrError::ImageTooLarge`] past [`MAX_IMAGE_PIXELS`];
    /// [`OcrError::InvalidImage`] if `pixels` does not hold exactly
    /// `width * height` bytes or the image is empty.
    pub fn new(width: u32, height: u32, pixels: Vec<u8>) -> Result<Self, OcrError> {
        let count = u64::from(width) * u64::from(height);
        if count > MAX_IMAGE_PIXELS {
            return Err(OcrError::ImageTooLarge);
        }
        if count == 0 || u64::try_from(pixels.len()).ok() != Some(count) {
            return Err(OcrError::InvalidImage);
        }
        Ok(Self {
            width,
            height,
            pixels,
        })
    }

    /// Decodes a PNG in safe Rust and converts it to grey. The size in its
    /// header is checked before any pixel memory is allocated.
    ///
    /// # Errors
    ///
    /// [`OcrError::InvalidImage`] for anything but a well-formed PNG;
    /// [`OcrError::ImageTooLarge`] past [`MAX_IMAGE_PIXELS`].
    pub fn from_png(bytes: &[u8]) -> Result<Self, OcrError> {
        let mut decoder = png::Decoder::new(Cursor::new(bytes));
        // RGBA at the pixel cap, the largest frame accepted.
        decoder.set_limits(png::Limits {
            bytes: usize::try_from(MAX_IMAGE_PIXELS * 4).unwrap_or(usize::MAX),
        });
        decoder.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16);
        let mut reader = decoder.read_info().map_err(|_| OcrError::InvalidImage)?;
        let (width, height) = {
            let info = reader.info();
            (info.width, info.height)
        };
        if u64::from(width) * u64::from(height) > MAX_IMAGE_PIXELS {
            return Err(OcrError::ImageTooLarge);
        }
        let size = reader.output_buffer_size().ok_or(OcrError::ImageTooLarge)?;
        let mut buffer = vec![0; size];
        let frame = reader
            .next_frame(&mut buffer)
            .map_err(|_| OcrError::InvalidImage)?;
        let channels = match frame.color_type {
            png::ColorType::Grayscale => 1,
            png::ColorType::GrayscaleAlpha => 2,
            png::ColorType::Rgb => 3,
            png::ColorType::Rgba => 4,
            png::ColorType::Indexed => return Err(OcrError::InvalidImage),
        };
        if frame.bit_depth != png::BitDepth::Eight {
            return Err(OcrError::InvalidImage);
        }
        let row = usize::try_from(frame.width).map_err(|_| OcrError::ImageTooLarge)? * channels;
        let mut pixels = Vec::with_capacity(
            usize::try_from(u64::from(frame.width) * u64::from(frame.height))
                .map_err(|_| OcrError::ImageTooLarge)?,
        );
        for line in buffer
            .chunks(frame.line_size)
            .take(usize::try_from(frame.height).unwrap_or(0))
        {
            let line = line.get(..row).ok_or(OcrError::InvalidImage)?;
            for pixel in line.chunks_exact(channels) {
                pixels.push(gray(pixel));
            }
        }
        Self::new(frame.width, frame.height, pixels)
    }

    /// Decodes a baseline or progressive JPEG in safe Rust (`zune-jpeg`,
    /// with its SIMD paths, the only `unsafe` code it has, turned off) and
    /// converts it to grey. The size in its header is checked before any
    /// pixel memory is allocated. The camera's orientation tag is returned
    /// beside it: photos are often stored sideways with a tag saying so.
    ///
    /// # Errors
    ///
    /// [`OcrError::InvalidImage`] for anything but a well-formed JPEG;
    /// [`OcrError::ImageTooLarge`] past [`MAX_IMAGE_PIXELS`].
    pub fn from_jpeg(bytes: &[u8]) -> Result<(Self, Rotation), OcrError> {
        use zune_jpeg::zune_core::bytestream::ZCursor;
        use zune_jpeg::zune_core::colorspace::ColorSpace;
        use zune_jpeg::zune_core::options::DecoderOptions;

        let options = DecoderOptions::default()
            .set_use_unsafe(false)
            .set_strict_mode(false)
            .set_max_width(usize::from(u16::MAX))
            .set_max_height(usize::from(u16::MAX))
            .jpeg_set_out_colorspace(ColorSpace::Luma);
        let mut decoder = zune_jpeg::JpegDecoder::new_with_options(ZCursor::new(bytes), options);
        decoder
            .decode_headers()
            .map_err(|_| OcrError::InvalidImage)?;
        let info = decoder.info().ok_or(OcrError::InvalidImage)?;
        let (width, height) = (u32::from(info.width), u32::from(info.height));
        if u64::from(width) * u64::from(height) > MAX_IMAGE_PIXELS {
            return Err(OcrError::ImageTooLarge);
        }
        let orientation = decoder
            .exif()
            .map_or(Rotation::None, |exif| exif_rotation(exif));
        let pixels = decoder.decode().map_err(|_| OcrError::InvalidImage)?;
        Ok((Self::new(width, height, pixels)?, orientation))
    }

    /// Decodes a PNG or a JPEG, told apart by their signatures, and turns it
    /// the way its orientation tag says.
    ///
    /// # Errors
    ///
    /// As [`GrayImage::from_png`] and [`GrayImage::from_jpeg`].
    pub fn from_image(bytes: &[u8]) -> Result<Self, OcrError> {
        if bytes.starts_with(PNG_SIGNATURE) {
            Self::from_png(bytes)
        } else if bytes.starts_with(JPEG_SIGNATURE) {
            let (image, rotation) = Self::from_jpeg(bytes)?;
            Ok(image.rotated(rotation))
        } else {
            Err(OcrError::InvalidImage)
        }
    }

    /// The image shrunk so neither side is longer than `max_side`, averaging
    /// each square of pixels it merges; unchanged if it already fits.
    /// Recognition needs no more than about 300 pixels per inch, and a
    /// phone photo has far more.
    pub fn fit_within(&self, max_side: u32) -> Self {
        let longest = self.width.max(self.height);
        if max_side == 0 || longest <= max_side {
            return self.clone();
        }
        let factor = longest.div_ceil(max_side);
        let (width, height) = ((self.width / factor).max(1), (self.height / factor).max(1));
        let (w, f) = (self.width as usize, factor as usize);
        let mut pixels = Vec::with_capacity(width as usize * height as usize);
        for y in 0..height as usize {
            for x in 0..width as usize {
                let mut sum = 0u32;
                for dy in 0..f {
                    let start = (y * f + dy) * w + x * f;
                    sum += self
                        .pixels
                        .get(start..start.saturating_add(f))
                        .map_or(0, |row| row.iter().map(|&p| u32::from(p)).sum());
                }
                let count = u32::try_from(f * f).unwrap_or(u32::MAX);
                pixels.push(u8::try_from(sum / count).unwrap_or(u8::MAX));
            }
        }
        Self {
            width,
            height,
            pixels,
        }
    }

    /// Width in pixels.
    pub fn width(&self) -> u32 {
        self.width
    }

    /// Height in pixels.
    pub fn height(&self) -> u32 {
        self.height
    }

    /// The pixels, rows top to bottom.
    pub fn pixels(&self) -> &[u8] {
        &self.pixels
    }

    /// The image turned by `rotation`.
    pub fn rotated(&self, rotation: Rotation) -> Self {
        let (w, h) = (self.width as usize, self.height as usize);
        let at = |x: usize, y: usize| self.pixels.get(y * w + x).copied().unwrap_or(0xff);
        let (width, height, pixels): (u32, u32, Vec<u8>) = match rotation {
            Rotation::None => return self.clone(),
            Rotation::Half => (
                self.width,
                self.height,
                (0..h)
                    .flat_map(|y| (0..w).map(move |x| (x, y)))
                    .map(|(x, y)| at(w - 1 - x, h - 1 - y))
                    .collect(),
            ),
            // New pixel (x, y) of an h-wide, w-tall image.
            Rotation::Clockwise => (
                self.height,
                self.width,
                (0..w)
                    .flat_map(|y| (0..h).map(move |x| (x, y)))
                    .map(|(x, y)| at(y, h - 1 - x))
                    .collect(),
            ),
            Rotation::Anticlockwise => (
                self.height,
                self.width,
                (0..w)
                    .flat_map(|y| (0..h).map(move |x| (x, y)))
                    .map(|(x, y)| at(w - 1 - y, x))
                    .collect(),
            ),
        };
        Self {
            width,
            height,
            pixels,
        }
    }
}

/// The first bytes of every PNG file.
pub const PNG_SIGNATURE: &[u8] = &[0x89, b'P', b'N', b'G', 0x0d, 0x0a, 0x1a, 0x0a];

/// The first bytes of every JPEG file: start of image, then a marker.
pub const JPEG_SIGNATURE: &[u8] = &[0xff, 0xd8, 0xff];

/// The turn that shows a photo upright, from its EXIF orientation tag
/// (0x0112 in the first image directory). `exif` starts at the TIFF header.
/// Mirrored orientations, and anything unreadable, count as upright.
pub fn exif_rotation(exif: &[u8]) -> Rotation {
    let little = match exif.get(..4) {
        Some([b'I', b'I', 42, 0]) => true,
        Some([b'M', b'M', 0, 42]) => false,
        _ => return Rotation::None,
    };
    let u16_at = |at: usize| {
        let pair: [u8; 2] = exif.get(at..at.checked_add(2)?)?.try_into().ok()?;
        Some(if little {
            u16::from_le_bytes(pair)
        } else {
            u16::from_be_bytes(pair)
        })
    };
    let u32_at = |at: usize| {
        let quad: [u8; 4] = exif.get(at..at.checked_add(4)?)?.try_into().ok()?;
        Some(if little {
            u32::from_le_bytes(quad)
        } else {
            u32::from_be_bytes(quad)
        })
    };
    let Some(directory) = u32_at(4).and_then(|offset| usize::try_from(offset).ok()) else {
        return Rotation::None;
    };
    let entries = u16_at(directory).unwrap_or(0);
    for index in 0..usize::from(entries) {
        let entry = directory.saturating_add(2).saturating_add(index * 12);
        if u16_at(entry) == Some(0x0112) {
            return match u16_at(entry.saturating_add(8)) {
                Some(3) => Rotation::Half,
                Some(6) => Rotation::Clockwise,
                Some(8) => Rotation::Anticlockwise,
                _ => Rotation::None,
            };
        }
    }
    Rotation::None
}

/// ITU-R BT.601 luma, with transparency over white.
fn gray(pixel: &[u8]) -> u8 {
    let (value, alpha) = match *pixel {
        [g] => (u32::from(g), 255),
        [g, a] => (u32::from(g), u32::from(a)),
        [r, g, b] => (
            (299 * u32::from(r) + 587 * u32::from(g) + 114 * u32::from(b)) / 1000,
            255,
        ),
        [r, g, b, a] => (
            (299 * u32::from(r) + 587 * u32::from(g) + 114 * u32::from(b)) / 1000,
            u32::from(a),
        ),
        _ => (255, 255),
    };
    u8::try_from((value * alpha + 255 * (255 - alpha)) / 255).unwrap_or(u8::MAX)
}

/// What recognition found.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Recognition {
    /// The text, lines separated by newlines.
    pub text: String,
    /// Mean word confidence, 0 to 100.
    pub mean_confidence: i32,
}

/// What every call needs besides its input.
#[derive(Clone, Debug)]
pub struct Bounds {
    /// Resolution of the image, in pixels per inch.
    pub ppi: u32,
    /// The longest one recognition may take.
    pub time_limit: Duration,
    /// Stops the call at Tesseract's next check, between words.
    pub cancel: CancellationToken,
}

/// Recognises the text in `image`.
///
/// # Errors
///
/// [`OcrError::Cancelled`], [`OcrError::TimedOut`], [`OcrError::InvalidModel`]
/// or [`OcrError::Failed`]; [`OcrError::Unavailable`] without Tesseract.
pub fn recognize(
    model: &Model,
    image: &GrayImage,
    bounds: &Bounds,
) -> Result<Recognition, OcrError> {
    imp::recognize(model, image, bounds)
}

/// Finds the quarter turn that makes `image` read best, and the recognition
/// at that turn. Costs up to four recognitions; it stops early when one is
/// confident.
///
/// # Errors
///
/// As [`recognize`].
pub fn detect_rotation(
    model: &Model,
    image: &GrayImage,
    bounds: &Bounds,
) -> Result<(Rotation, Recognition), OcrError> {
    /// A confidence above which the other turns are not tried.
    const CONFIDENT: i32 = 85;
    let mut best: Option<(Rotation, Recognition)> = None;
    for rotation in Rotation::ALL {
        let result = recognize(model, &image.rotated(rotation), bounds)?;
        let better = best
            .as_ref()
            .is_none_or(|(_, kept)| result.mean_confidence > kept.mean_confidence);
        let confident = result.mean_confidence >= CONFIDENT;
        if better {
            best = Some((rotation, result));
        }
        if confident {
            break;
        }
    }
    best.ok_or(OcrError::Failed)
}

/// Recognises `image` and writes a one-page PDF holding only its text,
/// invisible, to `output` (which must end in `.pdf` and not exist yet).
///
/// # Errors
///
/// [`OcrError::InvalidOutput`] for an unusable path, or as [`recognize`].
pub fn write_text_layer(
    model: &Model,
    image: &GrayImage,
    bounds: &Bounds,
    output: &Path,
) -> Result<Recognition, OcrError> {
    let base = output
        .to_str()
        .and_then(|path| path.strip_suffix(".pdf"))
        .filter(|_| !output.exists())
        .ok_or(OcrError::InvalidOutput)?;
    imp::write_text_layer(model, image, bounds, Path::new(base))
}

#[cfg(paperwarden_tesseract)]
mod imp {
    use super::*;
    use crate::ffi::Engine;

    fn run(
        model: &Model,
        image: &GrayImage,
        bounds: &Bounds,
    ) -> Result<(Engine, Recognition), OcrError> {
        let mut engine = Engine::new(&model.language, &model.bytes)?;
        let started = Instant::now();
        engine
            .recognize(image, bounds.ppi, &bounds.cancel, bounds.time_limit)
            .map_err(|error| match error {
                OcrError::Failed if started.elapsed() >= bounds.time_limit => OcrError::TimedOut,
                other => other,
            })?;
        let recognition = Recognition {
            text: engine.text()?,
            mean_confidence: engine.mean_confidence(),
        };
        Ok((engine, recognition))
    }

    pub(super) fn recognize(
        model: &Model,
        image: &GrayImage,
        bounds: &Bounds,
    ) -> Result<Recognition, OcrError> {
        run(model, image, bounds).map(|(_, recognition)| recognition)
    }

    pub(super) fn write_text_layer(
        model: &Model,
        image: &GrayImage,
        bounds: &Bounds,
        base: &Path,
    ) -> Result<Recognition, OcrError> {
        let (mut engine, recognition) = run(model, image, bounds)?;
        engine.write_text_layer(base)?;
        Ok(recognition)
    }
}

#[cfg(not(paperwarden_tesseract))]
mod imp {
    use super::*;

    pub(super) fn recognize(_: &Model, _: &GrayImage, _: &Bounds) -> Result<Recognition, OcrError> {
        Err(OcrError::Unavailable)
    }

    pub(super) fn write_text_layer(
        _: &Model,
        _: &GrayImage,
        _: &Bounds,
        _: &Path,
    ) -> Result<Recognition, OcrError> {
        let _ = Instant::now();
        Err(OcrError::Unavailable)
    }
}

/// Whether this build has Tesseract.
pub const fn available() -> bool {
    cfg!(paperwarden_tesseract)
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::indexing_slicing)]
mod tests {
    use super::*;

    fn image(width: u32, height: u32) -> GrayImage {
        let pixels = (0..width * height)
            .map(|i| u8::try_from(i % 251).unwrap())
            .collect();
        GrayImage::new(width, height, pixels).unwrap()
    }

    #[test]
    fn quarter_turns_compose_and_swap_the_sides() {
        let original = image(3, 2);
        let turned = original.rotated(Rotation::Clockwise);
        assert_eq!((turned.width(), turned.height()), (2, 3));
        // The top-left pixel ends at the top right after a clockwise turn.
        assert_eq!(turned.pixels[1], original.pixels[0]);
        let back = turned.rotated(Rotation::Anticlockwise);
        assert_eq!(back, original);
        let half = original.rotated(Rotation::Half);
        assert_eq!(half.rotated(Rotation::Half), original);
        assert_eq!(
            original
                .rotated(Rotation::Clockwise)
                .rotated(Rotation::Clockwise),
            half
        );
    }

    #[test]
    fn images_are_bounded_before_allocation() {
        assert_eq!(
            GrayImage::new(10_000, 10_000, Vec::new()),
            Err(OcrError::ImageTooLarge)
        );
        assert_eq!(
            GrayImage::new(2, 2, vec![0; 3]),
            Err(OcrError::InvalidImage)
        );
        assert_eq!(
            GrayImage::new(0, 5, Vec::new()),
            Err(OcrError::InvalidImage)
        );
    }

    #[test]
    fn only_png_decodes() {
        for bytes in [&b""[..], b"\x89PNG\r\n\x1a\n", b"%PDF-1.7", b"GIF89a"] {
            assert_eq!(GrayImage::from_png(bytes), Err(OcrError::InvalidImage));
        }
    }

    #[test]
    fn colour_and_transparency_become_grey_over_white() {
        assert_eq!(gray(&[0, 0, 0]), 0);
        assert_eq!(gray(&[255, 255, 255, 255]), 255);
        assert_eq!(gray(&[0, 0, 0, 0]), 255, "transparent is paper");
        assert_eq!(gray(&[0, 128]), 127);
    }

    #[test]
    fn models_are_checked_before_tesseract_sees_them() {
        let mut header = 3_i32.to_le_bytes().to_vec();
        header.extend([0; 40]);
        assert!(Model::new("eng", header.clone()).is_ok());
        assert_eq!(
            Model::new("../eng", header.clone()).unwrap_err(),
            OcrError::InvalidModel
        );
        assert_eq!(
            Model::new("", header.clone()).unwrap_err(),
            OcrError::InvalidModel
        );
        assert_eq!(
            Model::new("eng", b"%PDF-1.7".to_vec()).unwrap_err(),
            OcrError::InvalidModel
        );
        assert_eq!(
            Model::new("eng", (-1_i32).to_le_bytes().to_vec()).unwrap_err(),
            OcrError::InvalidModel
        );
    }
}
