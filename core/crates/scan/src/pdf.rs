//! A one-page PDF holding a scanned page as a greyscale image (#117).
//!
//! The writer is small enough to read in full: five objects (catalog, page
//! tree, page, image, content stream), a cross-reference table and a trailer.
//! The image is compressed with Flate after PNG "Up" prediction, which suits
//! scanned pages: rows repeat their neighbours wherever the paper is plain.
//! Nothing here reads a PDF; the app's pre-check and qpdf check the result.

use std::io::{self, Write};

use crate::Gray;

/// The longer side of A4 in points. A scan carries no physical size, so its
/// longer side is given this length, keeping its proportions: a sheet of
/// paper prints and views at about the size it was.
const LONG_SIDE_POINTS: f64 = 841.89;

/// Writes `page` as a one-page PDF to `output`.
///
/// # Errors
///
/// Any error from `output`.
pub fn write_page_pdf(page: &Gray, output: &mut impl Write) -> io::Result<()> {
    let (width, height) = (page.width(), page.height());
    let scale = LONG_SIDE_POINTS / f64::from(width.max(height));
    let (points_w, points_h) = (f64::from(width) * scale, f64::from(height) * scale);
    let image = compress(page);
    let content = format!("q {points_w:.2} 0 0 {points_h:.2} 0 0 cm /Im0 Do Q\n");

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
         /ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /FlateDecode \
         /DecodeParms << /Predictor 15 /Colors 1 /BitsPerComponent 8 /Columns {width} >> \
         /Length {} >>\nstream\n",
        image.len()
    )
    .into_bytes();
    image_object.extend_from_slice(&image);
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

/// The pixels with a PNG "Up" filter byte before each row (the first row has
/// nothing above it, so "None"), compressed with zlib.
fn compress(page: &Gray) -> Vec<u8> {
    let width = page.width() as usize;
    let mut filtered = Vec::with_capacity(page.pixels().len() + page.height() as usize);
    let mut previous: Option<&[u8]> = None;
    for row in page.pixels().chunks_exact(width) {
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
        let length = compress(&original).len();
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
}
