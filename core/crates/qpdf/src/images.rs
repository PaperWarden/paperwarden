//! Image recompression for [`Transform::Compress`](crate::Transform), in safe
//! Rust (#118).
//!
//! qpdf finds each image and hands over its samples or its JPEG data (in
//! `ffi.rs`); everything done to the pixels is here. JPEGs are decoded by
//! `zune-jpeg` with its SIMD paths, its only `unsafe` code, turned off;
//! images are encoded by `jpeg-encoder`, which forbids `unsafe` code without
//! its `simd` feature. A replacement is only used when it is clearly smaller
//! than what it replaces.

use jpeg_encoder::{ColorType, Encoder};
use zune_jpeg::zune_core::bytestream::ZCursor;
use zune_jpeg::zune_core::colorspace::ColorSpace;
use zune_jpeg::zune_core::options::DecoderOptions;

/// The most decoded image data one image may take: larger images are left
/// as they are. qpdf's own Flate and DCT limits are 64 MiB ([`crate::LIMITS`]).
pub(crate) const MAX_DECODED_BYTES: u64 = 100 << 20;

/// What an image's samples are, as qpdf gives them.
pub(crate) enum Data<'a> {
    /// 8-bit samples, `components` per pixel, row after row.
    Samples(&'a [u8]),
    /// A complete JPEG (the stream's only filter was `DCTDecode`).
    Jpeg(&'a [u8]),
}

/// An image to recompress.
pub(crate) struct Source<'a> {
    /// `/Width`.
    pub(crate) width: u32,
    /// `/Height`.
    pub(crate) height: u32,
    /// 1 (grey) or 3 (RGB), from its colour space.
    pub(crate) components: u8,
    /// Its data.
    pub(crate) data: Data<'a>,
    /// The length of the stream as stored now, filters and all.
    pub(crate) stored_len: usize,
}

/// A smaller replacement for an image.
#[derive(Debug, Eq, PartialEq)]
pub(crate) struct Recompressed {
    /// The new `/Width`.
    pub(crate) width: u32,
    /// The new `/Height`.
    pub(crate) height: u32,
    /// The new stream data, to be stored with `/DCTDecode`.
    pub(crate) jpeg: Vec<u8>,
}

/// How hard to compress.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) struct Settings {
    /// Images are shrunk to at most this many pixels per inch of the largest
    /// page they appear on.
    pub(crate) pixels_per_inch: u32,
    /// JPEG quality, 1 to 100.
    pub(crate) quality: u8,
}

/// A replacement for `source`, at most `max_side` pixels on its longer side,
/// or `None` if it cannot be decoded, is not ours to change, or would not
/// come out at least a tenth smaller than it is.
pub(crate) fn recompress(source: &Source<'_>, max_side: u32, quality: u8) -> Option<Recompressed> {
    let (width, height, components) = (source.width, source.height, source.components);
    if width == 0 || height == 0 || !matches!(components, 1 | 3) {
        return None;
    }
    let decoded = u64::from(width) * u64::from(height) * u64::from(components);
    if decoded > MAX_DECODED_BYTES {
        return None;
    }
    let owned;
    let samples: &[u8] = match source.data {
        Data::Samples(samples) => samples,
        Data::Jpeg(jpeg) => {
            owned = decode_jpeg(jpeg, width, height, components)?;
            &owned
        }
    };
    let expected = usize::try_from(decoded).ok()?;
    // Short data is not ours to guess at; trailing bytes are ignored, as
    // PDF readers do.
    let samples = samples.get(..expected)?;
    let (new_width, new_height) = fitted(width, height, max_side);
    let shrunk;
    let pixels = if (new_width, new_height) == (width, height) {
        samples
    } else {
        shrunk = shrink(samples, width, height, components, new_width, new_height)?;
        &shrunk
    };
    let jpeg = encode(pixels, new_width, new_height, components, quality)?;
    // Worth a generation of JPEG loss only if clearly smaller.
    (jpeg.len().saturating_mul(10) < source.stored_len.saturating_mul(9)).then_some(Recompressed {
        width: new_width,
        height: new_height,
        jpeg,
    })
}

/// `jpeg`'s samples, if it is `width` x `height` with `components`
/// components.
pub(crate) fn decode_jpeg(jpeg: &[u8], width: u32, height: u32, components: u8) -> Option<Vec<u8>> {
    let colorspace = if components == 1 {
        ColorSpace::Luma
    } else {
        ColorSpace::RGB
    };
    let options = DecoderOptions::default()
        .set_use_unsafe(false)
        .set_strict_mode(false)
        .set_max_width(usize::from(u16::MAX))
        .set_max_height(usize::from(u16::MAX))
        .jpeg_set_out_colorspace(colorspace);
    let mut decoder = zune_jpeg::JpegDecoder::new_with_options(ZCursor::new(jpeg), options);
    decoder.decode_headers().ok()?;
    let info = decoder.info()?;
    // The JPEG must be the image its dictionary describes: same size, and
    // the same number of components (a CMYK JPEG is left alone).
    if (u32::from(info.width), u32::from(info.height)) != (width, height)
        || usize::from(info.components) != usize::from(components)
    {
        return None;
    }
    decoder.decode().ok()
}

/// `width` x `height` shrunk, keeping its proportions, so its longer side is
/// at most `max_side`; unchanged if it already fits.
fn fitted(width: u32, height: u32, max_side: u32) -> (u32, u32) {
    let longest = width.max(height);
    if max_side == 0 || longest <= max_side {
        return (width, height);
    }
    let scale = f64::from(max_side) / f64::from(longest);
    // Both results are at most the inputs, so they fit in u32.
    #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
    let side = |value: u32| ((f64::from(value) * scale).round() as u32).max(1);
    (side(width), side(height))
}

/// For each of `to` output positions, the run of the `from` input positions
/// it covers: every input position belongs to exactly one run.
fn runs(from: u32, to: u32) -> Vec<(usize, usize)> {
    let (from, to) = (u64::from(from), u64::from(to));
    (0..to)
        .map(|index| {
            let start = index * from / to;
            let end = ((index + 1) * from / to).max(start + 1);
            // Both are at most `from`, a u32.
            #[allow(clippy::cast_possible_truncation)]
            (start as usize, end as usize)
        })
        .collect()
}

/// `samples` (`width` x `height`, `components` per pixel) shrunk to
/// `new_width` x `new_height` by averaging the pixels each output pixel
/// covers.
fn shrink(
    samples: &[u8],
    width: u32,
    height: u32,
    components: u8,
    new_width: u32,
    new_height: u32,
) -> Option<Vec<u8>> {
    let channels = usize::from(components);
    let row_len = usize::try_from(width).ok()?.checked_mul(channels)?;
    let columns = runs(width, new_width);
    let mut out = Vec::with_capacity(
        usize::try_from(u64::from(new_width) * u64::from(new_height)).ok()? * channels,
    );
    let mut sums = vec![0_u32; row_len];
    for (top, bottom) in runs(height, new_height) {
        sums.iter_mut().for_each(|sum| *sum = 0);
        for row in samples.chunks_exact(row_len).skip(top).take(bottom - top) {
            for (sum, &sample) in sums.iter_mut().zip(row) {
                *sum += u32::from(sample);
            }
        }
        let rows = u32::try_from(bottom - top).ok()?;
        for &(left, right) in &columns {
            let count = rows * u32::try_from(right - left).ok()?;
            for channel in 0..channels {
                let total: u32 = sums
                    .iter()
                    .skip(left * channels + channel)
                    .step_by(channels)
                    .take(right - left)
                    .sum();
                // An average of bytes is a byte.
                #[allow(clippy::cast_possible_truncation)]
                out.push(((total + count / 2) / count) as u8);
            }
        }
    }
    Some(out)
}

/// `pixels` as a baseline JPEG at `quality`.
pub(crate) fn encode(
    pixels: &[u8],
    width: u32,
    height: u32,
    components: u8,
    quality: u8,
) -> Option<Vec<u8>> {
    let (width, height) = (u16::try_from(width).ok()?, u16::try_from(height).ok()?);
    let color = if components == 1 {
        ColorType::Luma
    } else {
        ColorType::Rgb
    };
    let mut jpeg = Vec::new();
    Encoder::new(&mut jpeg, quality)
        .encode(pixels, width, height, color)
        .ok()?;
    Some(jpeg)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A smooth RGB gradient with a little texture, like a photo.
    fn photo(width: u32, height: u32) -> Vec<u8> {
        let mut out = Vec::new();
        for y in 0..height {
            for x in 0..width {
                let noise = ((x * 7919 + y * 104_729) % 13) as u8;
                out.push((x * 255 / width) as u8 ^ noise);
                out.push((y * 255 / height) as u8);
                out.push(((x + y) * 127 / (width + height)) as u8 + noise);
            }
        }
        out
    }

    #[test]
    fn a_large_raw_image_is_shrunk_to_the_limit_and_encoded() {
        let samples = photo(1200, 800);
        let source = Source {
            width: 1200,
            height: 800,
            components: 3,
            data: Data::Samples(&samples),
            stored_len: samples.len(),
        };
        let out = recompress(&source, 600, 75).unwrap();
        assert_eq!((out.width, out.height), (600, 400));
        assert!(out.jpeg.starts_with(&[0xFF, 0xD8]));
        assert!(out.jpeg.len() < samples.len() / 10);
        // The JPEG decodes back to what the dictionary will say.
        let back = decode_jpeg(&out.jpeg, 600, 400, 3).unwrap();
        assert_eq!(back.len(), 600 * 400 * 3);
    }

    #[test]
    fn a_jpeg_is_decoded_shrunk_and_kept_only_if_smaller() {
        let samples = photo(800, 600);
        let original = encode(&samples, 800, 600, 3, 95).unwrap();
        let source = |stored_len| Source {
            width: 800,
            height: 600,
            components: 3,
            data: Data::Jpeg(&original),
            stored_len,
        };
        let out = recompress(&source(original.len()), 400, 60).unwrap();
        assert_eq!((out.width, out.height), (400, 300));
        assert!(out.jpeg.len() < original.len());
        // Already that small: not worth another generation of loss.
        assert_eq!(recompress(&source(out.jpeg.len()), 400, 60), None);
    }

    #[test]
    fn grey_images_stay_grey() {
        let samples: Vec<u8> = (0..400 * 400)
            .map(|i| (i % 400 * 255 / 400) as u8)
            .collect();
        let source = Source {
            width: 400,
            height: 400,
            components: 1,
            data: Data::Samples(&samples),
            stored_len: samples.len(),
        };
        let out = recompress(&source, 200, 75).unwrap();
        assert_eq!(
            decode_jpeg(&out.jpeg, 200, 200, 1).unwrap().len(),
            200 * 200
        );
    }

    #[test]
    fn images_that_do_not_match_their_dictionary_are_left_alone() {
        let samples = photo(100, 100);
        let jpeg = encode(&samples, 100, 100, 3, 90).unwrap();
        let wrong_size = Source {
            width: 120,
            height: 100,
            components: 3,
            data: Data::Jpeg(&jpeg),
            stored_len: usize::MAX,
        };
        assert_eq!(recompress(&wrong_size, 50, 75), None);
        let wrong_components = Source {
            components: 1,
            width: 100,
            ..wrong_size
        };
        assert_eq!(recompress(&wrong_components, 50, 75), None);
        let short = Source {
            width: 100,
            height: 100,
            components: 3,
            data: Data::Samples(&samples[..1000]),
            stored_len: usize::MAX,
        };
        assert_eq!(recompress(&short, 50, 75), None);
        let cmyk = Source {
            components: 4,
            data: Data::Samples(&samples),
            ..short
        };
        assert_eq!(recompress(&cmyk, 50, 75), None);
        let not_jpeg = Source {
            components: 3,
            data: Data::Jpeg(b"not a jpeg"),
            ..cmyk
        };
        assert_eq!(recompress(&not_jpeg, 50, 75), None);
    }

    #[test]
    fn too_large_images_are_not_decoded() {
        let source = Source {
            width: 10_000,
            height: 10_000,
            components: 3,
            data: Data::Samples(&[]),
            stored_len: usize::MAX,
        };
        assert_eq!(recompress(&source, 100, 75), None);
    }

    #[test]
    fn shrinking_averages_and_covers_every_pixel() {
        // A 4x2 grey image to 2x1: each output pixel averages a 2x2 square.
        let samples = [0, 10, 100, 110, 20, 30, 120, 130];
        assert_eq!(shrink(&samples, 4, 2, 1, 2, 1).unwrap(), vec![15, 115]);
        assert_eq!(fitted(3000, 2000, 1500), (1500, 1000));
        assert_eq!(fitted(100, 50, 1500), (100, 50));
        assert_eq!(fitted(10_000, 3, 100), (100, 1));
        // Uneven ratios: every input column lands in exactly one run.
        let spans = runs(7, 3);
        assert_eq!(spans.first().unwrap().0, 0);
        assert_eq!(spans.last().unwrap().1, 7);
        assert!(spans.windows(2).all(|pair| pair[0].1 == pair[1].0));
    }
}
