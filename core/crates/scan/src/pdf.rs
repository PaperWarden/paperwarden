//! A one-page PDF holding one image: a scanned page (#117) or a photo
//! (Images to PDF, #121).
//!
//! The writer is small enough to read in full: five objects (catalog, page
//! tree, page, image, content stream), a cross-reference table and a trailer.
//! Raw samples are compressed with Flate after PNG "Up" prediction, which
//! suits scanned pages and screenshots: rows repeat their neighbours wherever
//! the picture is plain. JPEG data is stored as it is. Nothing here reads a
//! PDF; the app's pre-check and qpdf check the result.

use std::io::{self, Write};

use crate::photo::{Encoded, Photo};
use crate::Gray;

/// The longer side of A4 in points. A scan carries no physical size, so its
/// longer side is given this length, keeping its proportions: a sheet of
/// paper prints and views at about the size it was.
const LONG_SIDE_POINTS: f64 = 841.89;

/// The blank border around an image placed on a paper size: 1 cm.
pub const MARGIN_POINTS: f64 = 28.35;

/// The page an image is placed on.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Layout {
    /// A page the shape of the image, its longer side as long as A4's.
    Fit,
    /// A sheet of paper, `width` x `height` points upright, turned to
    /// landscape for a landscape image. The image is centred within a
    /// [`MARGIN_POINTS`] border, as large as fits, its proportions kept.
    Paper {
        /// Upright width in points.
        width: f64,
        /// Upright height in points.
        height: f64,
    },
}

impl Layout {
    /// A4: 210 x 297 mm.
    pub const A4: Self = Self::Paper {
        width: 595.28,
        height: 841.89,
    };
    /// US Letter: 8.5 x 11 inches.
    pub const LETTER: Self = Self::Paper {
        width: 612.0,
        height: 792.0,
    };

    /// The page size, and where the image goes on it (x, y, width, height),
    /// all in points, for an image of `width` x `height` pixels.
    pub fn place(self, width: u32, height: u32) -> ((f64, f64), (f64, f64, f64, f64)) {
        let (w, h) = (f64::from(width.max(1)), f64::from(height.max(1)));
        match self {
            Self::Fit => {
                let scale = LONG_SIDE_POINTS / w.max(h);
                let (pw, ph) = (w * scale, h * scale);
                ((pw, ph), (0.0, 0.0, pw, ph))
            }
            Self::Paper { width, height } => {
                let (pw, ph) = if w > h {
                    (width.max(height), width.min(height))
                } else {
                    (width.min(height), width.max(height))
                };
                let (room_w, room_h) = (pw - 2.0 * MARGIN_POINTS, ph - 2.0 * MARGIN_POINTS);
                let scale = (room_w / w).min(room_h / h);
                let (iw, ih) = (w * scale, h * scale);
                ((pw, ph), ((pw - iw) / 2.0, (ph - ih) / 2.0, iw, ih))
            }
        }
    }
}

/// Writes `page` as a one-page PDF to `output`.
///
/// # Errors
///
/// Any error from `output`.
pub fn write_page_pdf(page: &Gray, output: &mut impl Write) -> io::Result<()> {
    let image = compress(page.pixels(), page.width(), 1);
    let dictionary = format!(
        "/ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /FlateDecode \
         /DecodeParms << /Predictor 15 /Colors 1 /BitsPerComponent 8 /Columns {} >>",
        page.width()
    );
    write_pdf(
        page.width(),
        page.height(),
        &dictionary,
        &image,
        Layout::Fit,
        output,
    )
}

/// Writes `photo` as a one-page PDF on a `layout` page to `output`: Flate
/// for a PNG's samples, JPEG for a JPEG ([`Photo::encode`]).
///
/// # Errors
///
/// [`io::ErrorKind::InvalidData`] if the photo cannot be encoded; any error
/// from `output`.
pub fn write_photo_pdf(photo: Photo, layout: Layout, output: &mut impl Write) -> io::Result<()> {
    let (width, height, components) = (photo.width(), photo.height(), photo.components());
    let space = if components == 1 {
        "/DeviceGray"
    } else {
        "/DeviceRGB"
    };
    let encoded = photo
        .encode()
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?;
    let (dictionary, data) = match encoded {
        Encoded::Samples(samples) => (
            format!(
                "/ColorSpace {space} /BitsPerComponent 8 /Filter /FlateDecode \
                 /DecodeParms << /Predictor 15 /Colors {components} /BitsPerComponent 8 \
                 /Columns {width} >>"
            ),
            compress(&samples, width, components),
        ),
        Encoded::Jpeg(jpeg) => (
            format!("/ColorSpace {space} /BitsPerComponent 8 /Filter /DCTDecode"),
            jpeg,
        ),
    };
    write_pdf(width, height, &dictionary, &data, layout, output)
}

/// Writes the PDF: an image of `width` x `height` pixels whose dictionary
/// entries (beyond type, size and length) are `dictionary` and whose stream
/// is `image`, placed by `layout`.
fn write_pdf(
    width: u32,
    height: u32,
    dictionary: &str,
    image: &[u8],
    layout: Layout,
    output: &mut impl Write,
) -> io::Result<()> {
    let ((points_w, points_h), (x, y, image_w, image_h)) = layout.place(width, height);
    let content = format!("q {image_w:.2} 0 0 {image_h:.2} {x:.2} {y:.2} cm /Im0 Do Q\n");

    let mut pdf = Counting::new(output);
    let mut offsets = Vec::with_capacity(5);
    pdf.write_all(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")?;
    let mut object = |pdf: &mut Counting<_>, body: &[u8]| -> io::Result<()> {
        offsets.push(pdf.written);
        let number = offsets.len();
        writeln!(pdf, "{number} 0 obj")?;
        pdf.write_all(body)?;
        pdf.write_all(b"\nendobj\n")
    };
    object(&mut pdf, b"<< /Type /Catalog /Pages 2 0 R >>")?;
    object(&mut pdf, b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>")?;
    object(
        &mut pdf,
        format!(
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {points_w:.2} {points_h:.2}] \
             /Resources << /XObject << /Im0 4 0 R >> >> /Contents 5 0 R >>"
        )
        .as_bytes(),
    )?;
    let mut image_object = format!(
        "<< /Type /XObject /Subtype /Image /Width {width} /Height {height} \
         {dictionary} /Length {} >>\nstream\n",
        image.len()
    )
    .into_bytes();
    image_object.extend_from_slice(image);
    image_object.extend_from_slice(b"\nendstream");
    object(&mut pdf, &image_object)?;
    object(
        &mut pdf,
        format!(
            "<< /Length {} >>\nstream\n{content}endstream",
            content.len()
        )
        .as_bytes(),
    )?;

    let xref = pdf.written;
    write!(pdf, "xref\n0 {}\n0000000000 65535 f \n", offsets.len() + 1)?;
    for offset in &offsets {
        writeln!(pdf, "{offset:010} 00000 n ")?;
    }
    write!(
        pdf,
        "trailer\n<< /Size {} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n",
        offsets.len() + 1
    )?;
    pdf.flush()
}

/// The samples of an image `width` pixels wide with `components` per pixel,
/// with a PNG "Up" filter byte before each row (the first row has nothing
/// above it, so "None"), compressed with zlib.
fn compress(samples: &[u8], width: u32, components: u8) -> Vec<u8> {
    let row_len = (width as usize * usize::from(components)).max(1);
    let mut filtered = Vec::with_capacity(samples.len() + samples.len() / row_len + 1);
    let mut previous: Option<&[u8]> = None;
    for row in samples.chunks_exact(row_len) {
        match previous {
            None => {
                filtered.push(0);
                filtered.extend_from_slice(row);
            }
            Some(above) => {
                filtered.push(2);
                filtered.extend(row.iter().zip(above).map(|(&x, &b)| x.wrapping_sub(b)));
            }
        }
        previous = Some(row);
    }
    miniz_oxide::deflate::compress_to_vec_zlib(&filtered, 6)
}

/// Counts the bytes written, for the cross-reference offsets.
struct Counting<W> {
    inner: W,
    written: u64,
}

impl<W: Write> Counting<W> {
    fn new(inner: W) -> Self {
        Self { inner, written: 0 }
    }
}

impl<W: Write> Write for Counting<W> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let written = self.inner.write(buf)?;
        self.written += written as u64;
        Ok(written)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

#[cfg(test)]
#[allow(
    clippy::unwrap_used,
    clippy::indexing_slicing,
    clippy::panic,
    reason = "test code"
)]
mod tests {
    use super::*;

    fn page(width: u32, height: u32) -> Gray {
        let data = (0..width * height)
            .map(|i| {
                if (i / width).is_multiple_of(7) {
                    20u8
                } else {
                    250
                }
            })
            .collect();
        Gray::new(width, height, data).unwrap()
    }

    fn find(haystack: &[u8], needle: &[u8]) -> usize {
        haystack
            .windows(needle.len())
            .position(|window| window == needle)
            .unwrap()
    }

    #[test]
    fn the_cross_reference_offsets_point_at_their_objects() {
        let mut pdf = Vec::new();
        write_page_pdf(&page(120, 170), &mut pdf).unwrap();
        assert!(pdf.starts_with(b"%PDF-1.4\n"));
        assert!(pdf.ends_with(b"%%EOF\n"));
        let tail_at = pdf.len() - 64;
        let tail = std::str::from_utf8(&pdf[tail_at..]).unwrap();
        let startxref: usize = tail
            .rsplit("startxref\n")
            .next()
            .unwrap()
            .lines()
            .next()
            .unwrap()
            .parse()
            .unwrap();
        let table = std::str::from_utf8(&pdf[startxref..]).unwrap();
        assert!(table.starts_with("xref\n0 6\n"));
        for (number, line) in table.lines().skip(3).take(5).enumerate() {
            let offset: usize = line[..10].parse().unwrap();
            let header = format!("{} 0 obj\n", number + 1);
            assert!(
                pdf[offset..].starts_with(header.as_bytes()),
                "object {}",
                number + 1
            );
        }
    }

    #[test]
    fn the_image_decompresses_to_the_page() {
        let original = page(33, 20);
        let mut pdf = Vec::new();
        write_page_pdf(&original, &mut pdf).unwrap();
        let start = find(&pdf, b"stream\n") + b"stream\n".len();
        let length = compress(original.pixels(), 33, 1).len();
        let filtered =
            miniz_oxide::inflate::decompress_to_vec_zlib(&pdf[start..start + length]).unwrap();
        let mut pixels = Vec::new();
        let mut above = vec![0u8; 33];
        for row in filtered.as_chunks::<34>().0 {
            let line: Vec<u8> = match row[0] {
                0 => row[1..].to_vec(),
                2 => row[1..]
                    .iter()
                    .zip(&above)
                    .map(|(&d, &b)| d.wrapping_add(b))
                    .collect(),
                other => panic!("filter {other}"),
            };
            pixels.extend_from_slice(&line);
            above = line;
        }
        assert_eq!(pixels, original.pixels());
    }

    #[test]
    fn the_longer_side_is_a4_length_and_proportions_are_kept() {
        let mut pdf = Vec::new();
        write_page_pdf(&page(1200, 1600), &mut pdf).unwrap();
        let text = String::from_utf8_lossy(&pdf);
        assert!(
            text.contains("/MediaBox [0 0 631.42 841.89]"),
            "{text:.400}"
        );
        let mut landscape = Vec::new();
        write_page_pdf(&page(400, 300), &mut landscape).unwrap();
        assert!(String::from_utf8_lossy(&landscape).contains("/MediaBox [0 0 841.89 631.42]"));
    }

    #[test]
    fn a_photo_is_placed_on_paper_within_a_margin() {
        // A landscape photo on A4 turns the sheet; a portrait one does not.
        let ((pw, ph), (x, y, w, h)) = Layout::A4.place(4000, 3000);
        assert_eq!((pw, ph), (841.89, 595.28));
        assert!((h - (595.28 - 2.0 * MARGIN_POINTS)).abs() < 0.01, "{h}");
        assert!((w / h - 4.0 / 3.0).abs() < 1e-9);
        assert!((x - (pw - w) / 2.0).abs() < 1e-9 && (y - MARGIN_POINTS).abs() < 0.01);
        let ((pw, ph), (_, _, w, _)) = Layout::LETTER.place(1000, 3000);
        assert_eq!((pw, ph), (612.0, 792.0));
        assert!(w < 612.0 - 2.0 * MARGIN_POINTS);
        // Fit is the shape of the image, edge to edge.
        let ((pw, ph), placed) = Layout::Fit.place(300, 400);
        assert!((ph - 841.89).abs() < 1e-9 && (pw - 631.4175).abs() < 1e-6);
        assert_eq!(placed, (0.0, 0.0, pw, ph));
    }

    #[test]
    fn a_colour_photo_is_written_with_its_colours() {
        let samples: Vec<u8> = (0..4 * 5).flat_map(|i| [i as u8, 100, 200]).collect();
        let photo = Photo::new(4, 5, 3, samples.clone(), true).unwrap();
        let mut pdf = Vec::new();
        write_photo_pdf(photo, Layout::LETTER, &mut pdf).unwrap();
        let text = String::from_utf8_lossy(&pdf);
        assert!(text.contains("/ColorSpace /DeviceRGB"), "{text:.600}");
        assert!(text.contains("/Colors 3") && text.contains("/MediaBox [0 0 612.00 792.00]"));
        let start = find(&pdf, b"stream\n") + b"stream\n".len();
        let length = compress(&samples, 4, 3).len();
        let filtered =
            miniz_oxide::inflate::decompress_to_vec_zlib(&pdf[start..start + length]).unwrap();
        assert_eq!(filtered.len(), 5 * (1 + 12));

        let jpeg = Photo::new(16, 8, 1, vec![128; 128], false).unwrap();
        let mut pdf = Vec::new();
        write_photo_pdf(jpeg, Layout::Fit, &mut pdf).unwrap();
        let text = String::from_utf8_lossy(&pdf);
        assert!(text.contains("/ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /DCTDecode"));
        let start = find(&pdf, b"stream\n") + b"stream\n".len();
        assert!(pdf[start..].starts_with(&[0xff, 0xd8, 0xff]));
    }
}
