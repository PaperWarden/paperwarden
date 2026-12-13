//! Scan correction on synthetic photos with known corners (PW-016).
//!
//! A page is built from the corpus's OCR line (`tests/corpus/ocr`), placed
//! into a "photo" by a known perspective, then darkened unevenly and given
//! noise. Each case prints one JSON line: how far the found corners are from
//! the true ones, and the character error rate of Tesseract on the raw photo
//! and on the corrected page.
//!
//! The corner checks always run. The OCR comparison needs Tesseract's
//! sources and model (`python scripts/fetch_tesseract.py`), so it is
//! ignored by default:
//!
//! cargo test -p paperwarden-scan -- --include-ignored --nocapture

#![cfg(test)]
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::indexing_slicing,
    clippy::print_stdout,
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    reason = "test code"
)]

use std::fs;
use std::path::PathBuf;
use std::time::{Duration, Instant};

use paperwarden_core::CancellationToken;
use paperwarden_ocr::{recognize, Bounds, GrayImage, Model};
use paperwarden_scan::pdf::write_page_pdf;
use paperwarden_scan::{correct, project, rotate, whiten, Gray, Point, Quad};

fn root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..")
}

fn ocr_dir() -> PathBuf {
    std::env::var_os("PAPERWARDEN_CORPUS")
        .map_or_else(|| root().join("tests/corpus"), PathBuf::from)
        .join("ocr")
}

fn truth() -> String {
    let line = fs::read_to_string(ocr_dir().join("printed-line.txt")).unwrap();
    [line.trim(); LINES].join(" ")
}

const LINES: usize = 8;

/// A 150 ppi A4 page (1240 x 1754) with the corpus line eight times at half
/// size: 24 px capitals, about 11 pt at 150 ppi, like ordinary print.
fn page() -> Gray {
    let line = GrayImage::from_png(&fs::read(ocr_dir().join("printed-line.png")).unwrap()).unwrap();
    let (lw, lh) = (line.width() as usize, line.height() as usize);
    let (hw, hh) = (lw / 2, lh / 2);
    let half = |x: usize, y: usize| {
        let p = |dx: usize, dy: usize| u32::from(line.pixels()[(2 * y + dy) * lw + 2 * x + dx]);
        ((p(0, 0) + p(1, 0) + p(0, 1) + p(1, 1)) / 4) as u8
    };
    let (w, h) = (1240_usize, 1754_usize);
    let mut data = vec![245_u8; w * h];
    for copy in 0..LINES {
        let top = 200 + copy * 170;
        for y in 0..hh {
            for x in 0..hw {
                data[(top + y) * w + 150 + x] = half(x, y).min(245);
            }
        }
    }
    Gray::new(w as u32, h as u32, data).unwrap()
}

/// Darkens the photo from `bright` at the top left to `dark` at the bottom
/// right, and adds noise of up to ±`noise` levels.
fn light(photo: &Gray, bright: f64, dark: f64, noise: u32) -> Gray {
    let (w, h) = (photo.width(), photo.height());
    let mut seed = 0x9e37_79b9_u32;
    let data = photo
        .pixels()
        .iter()
        .enumerate()
        .map(|(i, &p)| {
            let (x, y) = ((i as u32 % w) as f64, (i as u32 / w) as f64);
            let t = (x / f64::from(w) + y / f64::from(h)) / 2.0;
            let factor = bright + (dark - bright) * t;
            seed ^= seed << 13;
            seed ^= seed >> 17;
            seed ^= seed << 5;
            let jitter = if noise == 0 {
                0.0
            } else {
                f64::from(seed % (2 * noise + 1)) - f64::from(noise)
            };
            (f64::from(p) * factor + jitter).clamp(0.0, 255.0) as u8
        })
        .collect();
    Gray::new(w, h, data).unwrap()
}

struct Case {
    name: &'static str,
    photo: Gray,
    corners: Option<Quad>,
}

fn quad(points: [(f64, f64); 4]) -> Quad {
    points.map(|(x, y)| Point { x, y })
}

fn cases() -> Vec<Case> {
    let page = page();
    let tilted = quad([
        (300.0, 200.0),
        (1420.0, 290.0),
        (1510.0, 1990.0),
        (190.0, 1900.0),
    ]);
    let steep = quad([
        (560.0, 300.0),
        (1180.0, 250.0),
        (1640.0, 2180.0),
        (70.0, 2230.0),
    ]);
    vec![
        Case {
            name: "perspective, even light",
            photo: project(&page, &tilted, 1700, 2200, 70).unwrap(),
            corners: Some(tilted),
        },
        Case {
            name: "perspective, shadow and noise",
            photo: light(
                &project(&page, &tilted, 1700, 2200, 70).unwrap(),
                1.0,
                0.55,
                12,
            ),
            corners: Some(tilted),
        },
        Case {
            name: "steep perspective, dim",
            photo: light(
                &project(&page, &steep, 1700, 2300, 50).unwrap(),
                0.7,
                0.45,
                8,
            ),
            corners: Some(steep),
        },
        Case {
            // A flatbed scan: the page fills the frame, turned 4 degrees.
            name: "flat scan, 4 degrees",
            photo: rotate(&page, -4.0),
            corners: None,
        },
    ]
}

fn corner_error(found: &Quad, truth: &Quad) -> f64 {
    found
        .iter()
        .zip(truth)
        .map(|(a, b)| (a.x - b.x).hypot(a.y - b.y))
        .fold(0.0, f64::max)
}

fn normalized(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn cer(found: &str, truth: &str) -> f64 {
    let (a, b): (Vec<char>, Vec<char>) = (found.chars().collect(), truth.chars().collect());
    let mut row: Vec<usize> = (0..=b.len()).collect();
    for (i, ca) in a.iter().enumerate() {
        let mut previous = row[0];
        row[0] = i + 1;
        for (j, cb) in b.iter().enumerate() {
            let substitution = previous + usize::from(ca != cb);
            previous = row[j + 1];
            row[j + 1] = substitution.min(row[j] + 1).min(row[j + 1] + 1);
        }
    }
    row[b.len()] as f64 / b.len().max(1) as f64
}

#[test]
fn pages_are_found_and_flattened() {
    for case in cases() {
        let started = Instant::now();
        let corrected = correct(&case.photo).unwrap();
        let error = case
            .corners
            .map(|truth| corner_error(&corrected.corners, &truth));
        println!(
            "{{\"case\":{:?},\"corner_error_px\":{},\"skew\":{:.2},\"page\":[{},{}],\"ms\":{}}}",
            case.name,
            error.map_or_else(|| "null".to_owned(), |e| format!("{e:.1}")),
            corrected.skew,
            corrected.page.width(),
            corrected.page.height(),
            started.elapsed().as_millis()
        );
        if let Some(error) = error {
            // Within 1 % of the photo's diagonal (about 28 px).
            assert!(error < 28.0, "{}: corners off by {error:.1} px", case.name);
        } else {
            assert!(
                (corrected.skew - 4.0).abs() < 0.3,
                "{}: {}",
                case.name,
                corrected.skew
            );
        }
    }
}

#[test]
#[ignore = "needs `python scripts/fetch_tesseract.py`"]
fn correction_makes_photos_readable() {
    let model_dir = std::env::var_os("PAPERWARDEN_TESSDATA").map_or_else(
        || root().join("third_party/tesseract/tessdata"),
        PathBuf::from,
    );
    let model = Model::new("eng", fs::read(model_dir.join("eng.traineddata")).unwrap()).unwrap();
    let bounds = Bounds {
        ppi: 150,
        time_limit: Duration::from_secs(60),
        cancel: CancellationToken::new(),
    };
    let read = |image: &Gray| {
        let image = GrayImage::new(image.width(), image.height(), image.pixels().to_vec()).unwrap();
        recognize(&model, &image, &bounds).map_or_else(|_| String::new(), |r| normalized(&r.text))
    };
    let truth = truth();
    for case in cases() {
        let raw = cer(&read(&case.photo), &truth);
        let started = Instant::now();
        let corrected = correct(&case.photo).unwrap();
        let correct_ms = started.elapsed().as_millis();
        let fixed = cer(&read(&corrected.page), &truth);
        let saved = cer(&read(&whiten(&corrected.page)), &truth);
        println!(
            "{{\"case\":{:?},\"cer_raw\":{raw:.3},\"cer_corrected\":{fixed:.3},\"cer_saved\":{saved:.3},\"correct_ms\":{correct_ms}}}",
            case.name
        );
        assert!(fixed <= 0.02, "{}: corrected page CER {fixed}", case.name);
        assert!(saved <= 0.02, "{}: saved page CER {saved}", case.name);
        assert!(fixed <= raw, "{}: correction made it worse", case.name);
    }
}

/// The page as saved (#117): whitened paper compresses to a small PDF even
/// for a dim, noisy photo, and no text is lost.
#[test]
fn saved_pages_are_white_and_small() {
    for case in cases() {
        let page = whiten(&correct(&case.photo).unwrap().page);
        let pixels = page.pixels();
        let white = pixels.iter().filter(|&&p| p == 255).count() as f64 / pixels.len() as f64;
        let dark = pixels.iter().filter(|&&p| p < 100).count();
        let mut pdf = Vec::new();
        write_page_pdf(&page, &mut pdf).unwrap();
        println!(
            "{{\"case\":{:?},\"white\":{white:.2},\"pdf_kb\":{}}}",
            case.name,
            pdf.len() / 1024
        );
        assert!(white > 0.9, "{}: {white:.2} white", case.name);
        assert!(
            dark > 10_000,
            "{}: the text faded ({dark} dark pixels)",
            case.name
        );
        // Two to three megapixels each; a noisy page was 2 MB unwhitened.
        assert!(
            pdf.len() < 300 << 10,
            "{}: {} KB",
            case.name,
            pdf.len() >> 10
        );
    }
}
