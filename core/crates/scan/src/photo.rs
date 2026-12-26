//! Photos kept as they are, for Images to PDF (#121).
//!
//! Scanning ([`crate::correct`]) turns a photo of paper into a clean grey
//! page. Images to PDF keeps the picture itself: its colours, its framing
//! and, for PNG, every pixel. The image is still decoded here, in safe Rust,
//! and written again ([`crate::pdf`]), never copied byte for byte: what
//! reaches the PDF is pixels PaperWarden produced, with the camera's
//! metadata (including any location) left behind.
//!
//! - PNG is decoded with `png` and kept lossless (Flate in the PDF).
//!   Transparency is flattened onto white, as a page has no transparency.
//! - JPEG is decoded with `zune-jpeg` (its `unsafe` paths off), turned
//!   upright by its orientation tag, and encoded again as JPEG at
//!   [`JPEG_QUALITY`] with `jpeg-encoder`.
//!
//! Grey images stay grey. Sizes are checked against [`MAX_PIXELS`] before
//! any pixel memory is allocated.
//!
//! Convert (#126) writes the decoded picture back out as its own file, PNG
//! or JPEG ([`Photo::write_as`]), the same way: new pixels, no metadata.

use std::io::{self, Cursor, Write};

use paperwarden_ocr::{exif_rotation, Rotation, JPEG_SIGNATURE, PNG_SIGNATURE};

use crate::{ScanError, MAX_PIXELS};

/// The JPEG quality photos are written at: close to what cameras use, so a
/// photo keeps its look and is not much larger than it was.
pub const JPEG_QUALITY: u8 = 90;

/// A decoded photo: 8-bit grey or RGB, rows top to bottom.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Photo {
    width: u32,
    height: u32,
    components: u8,
    pixels: Vec<u8>,
    lossless: bool,
}

/// The file a [`Photo`] is written as (Convert, #126).
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ImageFormat {
    /// Lossless. Transparency has already been flattened onto white.
    Png,
    /// At [`JPEG_QUALITY`].
    Jpeg,
}

/// How a [`Photo`] is stored in the PDF.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum Encoded {
    /// Raw samples, to be compressed with Flate (from a PNG).
    Samples(Vec<u8>),
    /// A JPEG file (from a JPEG).
    Jpeg(Vec<u8>),
}

impl Photo {
    /// A photo from raw samples, one byte per component.
    ///
    /// # Errors
    ///
    /// [`ScanError::TooLarge`] past [`MAX_PIXELS`]; [`ScanError::InvalidImage`]
    /// for an empty image, `components` other than 1 or 3, or `pixels` of
    /// the wrong length.
    pub fn new(
        width: u32,
        height: u32,
        components: u8,
        pixels: Vec<u8>,
        lossless: bool,
    ) -> Result<Self, ScanError> {
        let count = u64::from(width) * u64::from(height);
        if count > MAX_PIXELS {
            return Err(ScanError::TooLarge);
        }
        if count == 0 || !matches!(components, 1 | 3) {
            return Err(ScanError::InvalidImage);
        }
        if u64::try_from(pixels.len()).ok() != Some(count * u64::from(components)) {
            return Err(ScanError::InvalidImage);
        }
        Ok(Self {
            width,
            height,
            components,
            pixels,
            lossless,
        })
    }

    /// Decodes a PNG or a JPEG, told apart by their signatures, upright.
    ///
    /// # Errors
    ///
    /// [`ScanError::InvalidImage`] for anything but a well-formed PNG or
    /// JPEG; [`ScanError::TooLarge`] past [`MAX_PIXELS`].
    pub fn decode(bytes: &[u8]) -> Result<Self, ScanError> {
        if bytes.starts_with(PNG_SIGNATURE) {
            Self::from_png(bytes)
        } else if bytes.starts_with(JPEG_SIGNATURE) {
            Self::from_jpeg(bytes)
        } else {
            Err(ScanError::InvalidImage)
        }
    }

    fn from_png(bytes: &[u8]) -> Result<Self, ScanError> {
        let mut decoder = png::Decoder::new(Cursor::new(bytes));
        // RGBA at the pixel cap, the largest frame accepted.
        decoder.set_limits(png::Limits {
            bytes: usize::try_from(MAX_PIXELS * 4).unwrap_or(usize::MAX),
        });
        decoder.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16);
        let mut reader = decoder.read_info().map_err(|_| ScanError::InvalidImage)?;
        let (width, height) = {
            let info = reader.info();
            (info.width, info.height)
        };
        if u64::from(width) * u64::from(height) > MAX_PIXELS {
            return Err(ScanError::TooLarge);
        }
        let size = reader.output_buffer_size().ok_or(ScanError::TooLarge)?;
        let mut buffer = vec![0; size];
        let frame = reader
            .next_frame(&mut buffer)
            .map_err(|_| ScanError::InvalidImage)?;
        if frame.bit_depth != png::BitDepth::Eight {
            return Err(ScanError::InvalidImage);
        }
        let (channels, components): (usize, u8) = match frame.color_type {
            png::ColorType::Grayscale => (1, 1),
            png::ColorType::GrayscaleAlpha => (2, 1),
            png::ColorType::Rgb => (3, 3),
            png::ColorType::Rgba => (4, 3),
            png::ColorType::Indexed => return Err(ScanError::InvalidImage),
        };
        let columns = usize::try_from(frame.width).map_err(|_| ScanError::TooLarge)?;
        let rows = usize::try_from(frame.height).map_err(|_| ScanError::TooLarge)?;
        let mut pixels = Vec::with_capacity(
            columns
                .saturating_mul(rows)
                .saturating_mul(usize::from(components)),
        );
        for line in buffer.chunks(frame.line_size).take(rows) {
            let line = line
                .get(..columns.saturating_mul(channels))
                .ok_or(ScanError::InvalidImage)?;
            for pixel in line.chunks_exact(channels) {
                match pixel {
                    [grey] => pixels.push(*grey),
                    [grey, alpha] => pixels.push(on_white(*grey, *alpha)),
                    [r, g, b] => pixels.extend_from_slice(&[*r, *g, *b]),
                    [r, g, b, alpha] => pixels.extend_from_slice(&[
                        on_white(*r, *alpha),
                        on_white(*g, *alpha),
                        on_white(*b, *alpha),
                    ]),
                    _ => return Err(ScanError::InvalidImage),
                }
            }
        }
        Self::new(frame.width, frame.height, components, pixels, true)
    }

    fn from_jpeg(bytes: &[u8]) -> Result<Self, ScanError> {
        use zune_jpeg::zune_core::bytestream::ZCursor;
        use zune_jpeg::zune_core::colorspace::ColorSpace;
        use zune_jpeg::zune_core::options::DecoderOptions;

        let options = DecoderOptions::default()
            .set_use_unsafe(false)
            .set_strict_mode(false)
            .set_max_width(usize::from(u16::MAX))
            .set_max_height(usize::from(u16::MAX));
        let mut decoder = zune_jpeg::JpegDecoder::new_with_options(ZCursor::new(bytes), options);
        decoder
            .decode_headers()
            .map_err(|_| ScanError::InvalidImage)?;
        let info = decoder.info().ok_or(ScanError::InvalidImage)?;
        let (width, height) = (u32::from(info.width), u32::from(info.height));
        if u64::from(width) * u64::from(height) > MAX_PIXELS {
            return Err(ScanError::TooLarge);
        }
        // Grey photos stay grey; colour ones, CMYK and YCCK included, come
        // out as RGB.
        let grey = decoder.input_colorspace() == Some(ColorSpace::Luma);
        let (space, components) = if grey {
            (ColorSpace::Luma, 1)
        } else {
            (ColorSpace::RGB, 3)
        };
        decoder.set_options(options.jpeg_set_out_colorspace(space));
        let rotation = decoder
            .exif()
            .map_or(Rotation::None, |exif| exif_rotation(exif));
        let pixels = decoder.decode().map_err(|_| ScanError::InvalidImage)?;
        Ok(Self::new(width, height, components, pixels, false)?.rotated(rotation))
    }

    /// Width in pixels.
    pub fn width(&self) -> u32 {
        self.width
    }

    /// Height in pixels.
    pub fn height(&self) -> u32 {
        self.height
    }

    /// 1 for grey, 3 for RGB.
    pub fn components(&self) -> u8 {
        self.components
    }

    /// The samples, rows top to bottom.
    pub fn pixels(&self) -> &[u8] {
        &self.pixels
    }

    /// The photo shrunk so neither side is longer than `max_side`, averaging
    /// each square of pixels it merges; unchanged if it already fits.
    pub fn fit_within(self, max_side: u32) -> Self {
        let longest = self.width.max(self.height);
        if max_side == 0 || longest <= max_side {
            return self;
        }
        let factor = longest.div_ceil(max_side) as usize;
        let (width, height) = (
            (self.width as usize / factor).max(1),
            (self.height as usize / factor).max(1),
        );
        let components = usize::from(self.components);
        let stride = self.width as usize * components;
        let count = u32::try_from(factor * factor).unwrap_or(u32::MAX);
        let mut pixels = Vec::with_capacity(width * height * components);
        for y in 0..height {
            for x in 0..width {
                for c in 0..components {
                    let mut sum = 0u32;
                    for dy in 0..factor {
                        let row = (y * factor + dy) * stride;
                        for dx in 0..factor {
                            let at = row + (x * factor + dx) * components + c;
                            sum += u32::from(self.pixels.get(at).copied().unwrap_or(0xff));
                        }
                    }
                    pixels.push(u8::try_from(sum / count).unwrap_or(u8::MAX));
                }
            }
        }
        Self {
            width: u32::try_from(width).unwrap_or(1),
            height: u32::try_from(height).unwrap_or(1),
            pixels,
            ..self
        }
    }

    /// The photo turned by `rotation`.
    pub fn rotated(self, rotation: Rotation) -> Self {
        let (w, h) = (self.width as usize, self.height as usize);
        let components = usize::from(self.components);
        let pixel = |x: usize, y: usize| {
            let at = (y * w + x) * components;
            self.pixels.get(at..at + components)
        };
        let mut pixels = Vec::with_capacity(self.pixels.len());
        let (width, height) = match rotation {
            Rotation::None => return self,
            Rotation::Half => {
                for y in 0..h {
                    for x in 0..w {
                        pixels.extend_from_slice(pixel(w - 1 - x, h - 1 - y).unwrap_or(&[]));
                    }
                }
                (self.width, self.height)
            }
            // New pixel (x, y) of an h-wide, w-tall image.
            Rotation::Clockwise => {
                for y in 0..w {
                    for x in 0..h {
                        pixels.extend_from_slice(pixel(y, h - 1 - x).unwrap_or(&[]));
                    }
                }
                (self.height, self.width)
            }
            Rotation::Anticlockwise => {
                for y in 0..w {
                    for x in 0..h {
                        pixels.extend_from_slice(pixel(w - 1 - y, x).unwrap_or(&[]));
                    }
                }
                (self.height, self.width)
            }
        };
        Self {
            width,
            height,
            pixels,
            ..self
        }
    }

    /// The photo as stored in the PDF: lossless samples for a PNG, JPEG at
    /// [`JPEG_QUALITY`] for a JPEG.
    ///
    /// # Errors
    ///
    /// [`ScanError::TooLarge`] for a side JPEG cannot hold (over 65535).
    pub fn encode(self) -> Result<Encoded, ScanError> {
        if self.lossless {
            return Ok(Encoded::Samples(self.pixels));
        }
        let (Ok(width), Ok(height)) = (u16::try_from(self.width), u16::try_from(self.height))
        else {
            return Err(ScanError::TooLarge);
        };
        let color = if self.components == 1 {
            jpeg_encoder::ColorType::Luma
        } else {
            jpeg_encoder::ColorType::Rgb
        };
        let mut jpeg = Vec::new();
        jpeg_encoder::Encoder::new(&mut jpeg, JPEG_QUALITY)
            .encode(&self.pixels, width, height, color)
            .map_err(|_| ScanError::InvalidImage)?;
        Ok(Encoded::Jpeg(jpeg))
    }
}

impl Photo {
    /// Writes the photo to `output` as a `format` file: upright, with no
    /// metadata, grey if it is grey.
    ///
    /// # Errors
    ///
    /// The writer's own errors; [`io::ErrorKind::InvalidData`] for a side a
    /// JPEG cannot hold (over 65535) or a photo the encoder refuses.
    pub fn write_as(&self, format: ImageFormat, output: impl Write) -> io::Result<()> {
        let grey = self.components == 1;
        match format {
            ImageFormat::Png => {
                let mut encoder = png::Encoder::new(output, self.width, self.height);
                encoder.set_color(if grey {
                    png::ColorType::Grayscale
                } else {
                    png::ColorType::Rgb
                });
                encoder.set_depth(png::BitDepth::Eight);
                let mut writer = encoder.write_header().map_err(png_error)?;
                writer.write_image_data(&self.pixels).map_err(png_error)?;
                writer.finish().map_err(png_error)
            }
            ImageFormat::Jpeg => {
                let (Ok(width), Ok(height)) =
                    (u16::try_from(self.width), u16::try_from(self.height))
                else {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "too large for a JPEG",
                    ));
                };
                let color = if grey {
                    jpeg_encoder::ColorType::Luma
                } else {
                    jpeg_encoder::ColorType::Rgb
                };
                jpeg_encoder::Encoder::new(output, JPEG_QUALITY)
                    .encode(&self.pixels, width, height, color)
                    .map_err(|error| match error {
                        jpeg_encoder::EncodingError::IoError(error) => error,
                        other => io::Error::new(io::ErrorKind::InvalidData, other.to_string()),
                    })
            }
        }
    }
}

fn png_error(error: png::EncodingError) -> io::Error {
    match error {
        png::EncodingError::IoError(error) => error,
        other => io::Error::new(io::ErrorKind::InvalidData, other.to_string()),
    }
}

/// `value` drawn with `alpha` over white.
fn on_white(value: u8, alpha: u8) -> u8 {
    let (v, a) = (u32::from(value), u32::from(alpha));
    u8::try_from((v * a + 255 * (255 - a) + 127) / 255).unwrap_or(u8::MAX)
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::indexing_slicing, reason = "test code")]
mod tests {
    use super::*;

    fn png(width: u32, height: u32, color: png::ColorType, data: &[u8]) -> Vec<u8> {
        let mut bytes = Vec::new();
        let mut encoder = png::Encoder::new(&mut bytes, width, height);
        encoder.set_color(color);
        encoder.set_depth(png::BitDepth::Eight);
        let mut writer = encoder.write_header().unwrap();
        writer.write_image_data(data).unwrap();
        writer.finish().unwrap();
        bytes
    }

    fn jpeg(width: u16, height: u16, color: jpeg_encoder::ColorType, data: &[u8]) -> Vec<u8> {
        let mut bytes = Vec::new();
        jpeg_encoder::Encoder::new(&mut bytes, 95)
            .encode(data, width, height, color)
            .unwrap();
        bytes
    }

    #[test]
    fn a_colour_png_keeps_every_pixel() {
        let data: Vec<u8> = (0..4 * 3 * 3).map(|i| (i * 7) as u8).collect();
        let photo = Photo::decode(&png(4, 3, png::ColorType::Rgb, &data)).unwrap();
        assert_eq!(
            (photo.width(), photo.height(), photo.components()),
            (4, 3, 3)
        );
        assert_eq!(photo.pixels(), data);
        assert_eq!(photo.encode().unwrap(), Encoded::Samples(data));
    }

    #[test]
    fn transparency_is_flattened_onto_white() {
        // Opaque red, half-transparent black, fully transparent.
        let data = [255, 0, 0, 255, 0, 0, 0, 128, 9, 9, 9, 0];
        let photo = Photo::decode(&png(3, 1, png::ColorType::Rgba, &data)).unwrap();
        assert_eq!(photo.pixels(), [255, 0, 0, 127, 127, 127, 255, 255, 255]);
        let grey =
            Photo::decode(&png(2, 1, png::ColorType::GrayscaleAlpha, &[0, 255, 0, 0])).unwrap();
        assert_eq!((grey.components(), grey.pixels()), (1, &[0, 255][..]));
    }

    #[test]
    fn a_colour_jpeg_stays_colour_and_a_grey_one_grey() {
        let rgb: Vec<u8> = (0..32 * 16).flat_map(|_| [200, 40, 40]).collect();
        let photo = Photo::decode(&jpeg(32, 16, jpeg_encoder::ColorType::Rgb, &rgb)).unwrap();
        assert_eq!(
            (photo.width(), photo.height(), photo.components()),
            (32, 16, 3)
        );
        let [r, g, b] = [photo.pixels()[0], photo.pixels()[1], photo.pixels()[2]];
        assert!(r > 180 && g < 70 && b < 70, "{r} {g} {b}");
        assert!(
            matches!(photo.encode().unwrap(), Encoded::Jpeg(j) if j.starts_with(JPEG_SIGNATURE))
        );

        let grey = Photo::decode(&jpeg(8, 8, jpeg_encoder::ColorType::Luma, &[90; 64])).unwrap();
        assert_eq!(grey.components(), 1);
    }

    #[test]
    fn anything_else_is_refused() {
        assert_eq!(Photo::decode(b"GIF89a"), Err(ScanError::InvalidImage));
        assert_eq!(
            Photo::decode(&[0xff, 0xd8, 0xff, 0]),
            Err(ScanError::InvalidImage)
        );
        let mut cut = png(4, 4, png::ColorType::Grayscale, &[1; 16]);
        cut.truncate(40);
        assert_eq!(Photo::decode(&cut), Err(ScanError::InvalidImage));
        assert_eq!(
            Photo::new(1, 1, 4, vec![0; 4], true),
            Err(ScanError::InvalidImage)
        );
        assert_eq!(
            Photo::new(100_000, 100_000, 1, Vec::new(), true),
            Err(ScanError::TooLarge)
        );
    }

    #[test]
    fn rotation_turns_rgb_pixels_whole() {
        // 2 x 1: red then blue.
        let photo = Photo::new(2, 1, 3, vec![255, 0, 0, 0, 0, 255], false).unwrap();
        let turned = photo.clone().rotated(Rotation::Clockwise);
        assert_eq!((turned.width(), turned.height()), (1, 2));
        assert_eq!(turned.pixels(), [255, 0, 0, 0, 0, 255]);
        let back = photo.clone().rotated(Rotation::Anticlockwise);
        assert_eq!(back.pixels(), [0, 0, 255, 255, 0, 0]);
        assert_eq!(
            photo.clone().rotated(Rotation::Half).pixels(),
            [0, 0, 255, 255, 0, 0]
        );
    }

    #[test]
    fn shrinking_averages_each_component() {
        // 4 x 2 RGB, shrunk by 2: two pixels, each the mean of a 2 x 2 block.
        let mut data = Vec::new();
        for value in [0u8, 10, 100, 110, 20, 30, 120, 130] {
            data.extend_from_slice(&[value, 255 - value, 7]);
        }
        let small = Photo::new(4, 2, 3, data, true).unwrap().fit_within(2);
        assert_eq!((small.width(), small.height()), (2, 1));
        assert_eq!(small.pixels(), [15, 240, 7, 115, 140, 7]);
    }
}
