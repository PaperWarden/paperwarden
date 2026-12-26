//! Large PDFs made in code, of about a given size.

use std::fmt::Write as _;

/// An A4 page scanned in colour at 300 pixels per inch, made up.
const SCAN: &[u8] = include_bytes!("../scan-a4-300dpi.jpg");

pub const KINDS: [&str; 3] = ["scans", "picture", "text"];

struct Pdf {
    bytes: Vec<u8>,
    offsets: Vec<usize>,
}

impl Pdf {
    fn object(&mut self, number: usize, head: &str, stream: Option<&[u8]>) {
        if self.offsets.len() <= number {
            self.offsets.resize(number + 1, 0);
        }
        self.offsets[number] = self.bytes.len();
        self.bytes.extend_from_slice(format!("{number} 0 obj\n{head}").as_bytes());
        if let Some(stream) = stream {
            self.bytes.extend_from_slice(b"\nstream\n");
            self.bytes.extend_from_slice(stream);
            self.bytes.extend_from_slice(b"\nendstream");
        }
        self.bytes.extend_from_slice(b"\nendobj\n");
    }
}

/// Numbers that do not compress and are the same in every run.
struct Noise(u64);

impl Noise {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }
}

/// A PDF of about `size` bytes, with a form of 20 text fields on page 1:
///
/// - `scans`: A4 scans, one JPEG a page, about 2 MB each;
/// - `picture`: one page with one Flate picture that does not compress;
/// - `text`: pages of text, each with its own compressed content.
pub fn make(kind: &str, size: usize) -> Vec<u8> {
    let mut pdf = Pdf {
        bytes: Vec::with_capacity(size + (1 << 20)),
        offsets: vec![0],
    };
    pdf.bytes.extend_from_slice(b"%PDF-1.7\n");
    let font = 3;
    let first_field = 4;
    let mut next = first_field + 20;
    let mut pages = Vec::new();
    let mut noise = Noise(151);
    let mut page = |pdf: &mut Pdf, resources: String, content: &[u8], extra: &str| {
        let (number, contents) = (next, next + 1);
        next += 2;
        let annots = if pages.is_empty() {
            let list: Vec<String> = (0..20).map(|n| format!("{} 0 R", first_field + n)).collect();
            format!("/Annots[{}]", list.join(" "))
        } else {
            String::new()
        };
        pdf.object(number, &format!("<</Type/Page/Parent 2 0 R/MediaBox[0 0 595 842]/Resources<</Font<</F1 {font} 0 R>>{resources}>>/Contents {contents} 0 R{annots}>>"), None);
        pdf.object(contents, &format!("<</Length {}{extra}>>", content.len()), Some(content));
        pages.push(number);
        number
    };
    match kind {
        "scans" | "picture" => {
            let mut images = Vec::new();
            if kind == "scans" {
                for n in 0..(size / SCAN.len()).max(1) {
                    // A different picture each time, as far as any tool can tell.
                    let mut jpeg = SCAN.to_vec();
                    jpeg.extend_from_slice(format!("page {n}").as_bytes());
                    images.push((2480, 3508, "/DCTDecode", jpeg));
                }
            } else {
                let width = 2000;
                let height = (size / (width * 3)).max(1);
                let samples: Vec<u8> = (0..width * height * 3).map(|_| (noise.next() >> 32) as u8).collect();
                images.push((width, height, "/FlateDecode", miniz_oxide::deflate::compress_to_vec_zlib(&samples, 1)));
            }
            // Images after the pages: numbers from 100 000 on.
            for (n, (width, height, filter, data)) in images.iter().enumerate() {
                let image = 100_000 + n;
                page(&mut pdf, format!("/XObject<</Im0 {image} 0 R>>"), b"q 595 0 0 842 0 0 cm /Im0 Do Q", "");
                pdf.object(image, &format!("<</Type/XObject/Subtype/Image/Width {width}/Height {height}/ColorSpace/DeviceRGB/BitsPerComponent 8/Filter{filter}/Length {}>>", data.len()), Some(data));
            }
        }
        _ => {
            while pdf.bytes.len() < size {
                let mut content = String::from("BT /F1 10 Tf 12 TL 50 800 Td\n");
                for _ in 0..60 {
                    content.push('(');
                    for _ in 0..13 {
                        let mut word = noise.next();
                        for _ in 0..2 + word % 9 {
                            word = word.rotate_right(5);
                            content.push(char::from(b'a' + (word % 26) as u8));
                        }
                        content.push(' ');
                    }
                    content.push_str(") Tj T*\n");
                }
                content.push_str("ET");
                let packed = miniz_oxide::deflate::compress_to_vec_zlib(content.as_bytes(), 6);
                page(&mut pdf, String::new(), &packed, "/Filter/FlateDecode");
            }
        }
    }
    let first = pages[0];
    for n in 0..20 {
        let y = 780 - n * 30;
        pdf.object(first_field + n, &format!("<</Type/Annot/Subtype/Widget/FT/Tx/T(field{n})/P {first} 0 R/Rect[50 {y} 300 {}]/DA(/F1 10 Tf 0 g)/F 4>>", y + 20), None);
    }
    let fields: Vec<String> = (0..20).map(|n| format!("{} 0 R", first_field + n)).collect();
    pdf.object(1, &format!("<</Type/Catalog/Pages 2 0 R/AcroForm<</Fields[{}]/DR<</Font<</F1 {font} 0 R>>>>/DA(/F1 10 Tf 0 g)>>>>", fields.join(" ")), None);
    let kids: Vec<String> = pages.iter().map(|page| format!("{page} 0 R")).collect();
    pdf.object(2, &format!("<</Type/Pages/Count {}/Kids[{}]>>", pages.len(), kids.join(" ")), None);
    pdf.object(font, "<</Type/Font/Subtype/Type1/BaseFont/Helvetica/Encoding/WinAnsiEncoding>>", None);
    // The table in sections, as the image numbers start far up.
    let table = pdf.bytes.len();
    let mut xref = String::from("xref\n0 1\n0000000000 65535 f \n");
    let used: Vec<usize> = (1..pdf.offsets.len()).filter(|&n| pdf.offsets[n] > 0).collect();
    let mut at = 0;
    while at < used.len() {
        let mut end = at + 1;
        while end < used.len() && used[end] == used[end - 1] + 1 {
            end += 1;
        }
        let _ = writeln!(xref, "{} {}", used[at], end - at);
        for &n in &used[at..end] {
            let _ = write!(xref, "{:010} 00000 n \n", pdf.offsets[n]);
        }
        at = end;
    }
    let _ = write!(xref, "trailer\n<</Size {}/Root 1 0 R>>\nstartxref\n{table}\n%%EOF\n", pdf.offsets.len());
    pdf.bytes.extend_from_slice(xref.as_bytes());
    pdf.bytes
}
