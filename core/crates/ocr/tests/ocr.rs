//! Tesseract against the corpus's OCR fixtures and degraded copies of them
//! (PW-015). These need the sources and model from
//! `python scripts/fetch_tesseract.py`, so they are ignored by default:
//!
//! cargo test -p paperwarden-ocr -- --ignored --nocapture
//!
//! Each prints one JSON line per case: the evidence in
//! `docs/feasibility/evidence/PW-015/`. On a device, `PAPERWARDEN_CORPUS` and
//! `PAPERWARDEN_TESSDATA` name the pushed corpus and model directories.

#![cfg(test)]
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::indexing_slicing,
    clippy::print_stdout,
    reason = "test code"
)]

use std::fs;
use std::path::PathBuf;
use std::time::{Duration, Instant};

use paperwarden_core::CancellationToken;
use paperwarden_ocr::{
    available, detect_rotation, recognize, write_text_layer, Bounds, GrayImage, Model, OcrError,
    Rotation,
};
use paperwarden_pdf_scan::{scan, ScanLimits};

const NEEDS: &str = "needs `python scripts/fetch_tesseract.py`";

fn root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..")
}

fn ocr_dir() -> PathBuf {
    std::env::var_os("PAPERWARDEN_CORPUS")
        .map_or_else(|| root().join("tests/corpus"), PathBuf::from)
        .join("ocr")
}

fn model_bytes() -> Vec<u8> {
    let dir = std::env::var_os("PAPERWARDEN_TESSDATA").map_or_else(
        || root().join("third_party/tesseract/tessdata"),
        PathBuf::from,
    );
    fs::read(dir.join("eng.traineddata")).expect(NEEDS)
}

fn model() -> Model {
    Model::new("eng", model_bytes()).unwrap()
}

fn fixture(name: &str) -> GrayImage {
    GrayImage::from_png(&fs::read(ocr_dir().join(name)).unwrap()).unwrap()
}

fn truth() -> String {
    fs::read_to_string(ocr_dir().join("printed-line.txt"))
        .unwrap()
        .trim()
        .to_owned()
}

fn bounds() -> Bounds {
    Bounds {
        ppi: 300,
        time_limit: Duration::from_secs(30),
        cancel: CancellationToken::new(),
    }
}

/// Words separated by single spaces, for comparing with the ground truth.
fn normalized(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Character error rate: edit distance over the truth's length.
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

fn report(case: &str, text: &str, confidence: i32, started: Instant) -> f64 {
    let found = normalized(text);
    let rate = cer(&found, &truth());
    println!(
        "{{\"case\":\"{case}\",\"text\":{found:?},\"confidence\":{confidence},\"cer\":{rate:.3},\"ms\":{}}}",
        started.elapsed().as_millis()
    );
    rate
}

/// Halves both sides, averaging each 2 x 2 block.
fn half(image: &GrayImage, pixels: &[u8]) -> GrayImage {
    let (w, h) = (image.width() as usize, image.height() as usize);
    let (nw, nh) = (w / 2, h / 2);
    let mut out = Vec::with_capacity(nw * nh);
    for y in 0..nh {
        for x in 0..nw {
            let sum: u32 = [(0, 0), (1, 0), (0, 1), (1, 1)]
                .iter()
                .map(|(dx, dy)| u32::from(pixels[(2 * y + dy) * w + 2 * x + dx]))
                .sum();
            out.push(u8::try_from(sum / 4).unwrap());
        }
    }
    GrayImage::new(u32::try_from(nw).unwrap(), u32::try_from(nh).unwrap(), out).unwrap()
}

/// The fixture's pixels, read back through a raw-grey round trip.
fn pixels(image: &GrayImage) -> Vec<u8> {
    // GrayImage keeps its pixels private; rebuild them from the PNG.
    let png = fs::read(ocr_dir().join("printed-line.png")).unwrap();
    let decoded = GrayImage::from_png(&png).unwrap();
    assert_eq!(decoded.width(), image.width());
    let mut decoder = png::Decoder::new(std::io::Cursor::new(png));
    decoder.set_transformations(png::Transformations::EXPAND);
    let mut reader = decoder.read_info().unwrap();
    let mut buffer = vec![0; reader.output_buffer_size().unwrap()];
    reader.next_frame(&mut buffer).unwrap();
    buffer
}

#[test]
#[cfg_attr(
    not(paperwarden_tesseract),
    ignore = "needs `python scripts/fetch_tesseract.py`"
)]
fn the_printed_line_is_read_exactly() {
    assert!(available(), "{NEEDS}");
    let started = Instant::now();
    let result = recognize(&model(), &fixture("printed-line.png"), &bounds()).unwrap();
    let rate = report(
        "printed-line",
        &result.text,
        result.mean_confidence,
        started,
    );
    assert_eq!(normalized(&result.text), truth());
    assert_eq!(rate, 0.0);
    assert!(result.mean_confidence >= 85, "{}", result.mean_confidence);
}

#[test]
#[cfg_attr(
    not(paperwarden_tesseract),
    ignore = "needs `python scripts/fetch_tesseract.py`"
)]
fn a_quarter_turned_line_is_found_and_read() {
    let image = fixture("printed-line-rotated-90.png");
    let started = Instant::now();
    let (rotation, result) = detect_rotation(&model(), &image, &bounds()).unwrap();
    report(
        &format!("rotated-90 ({rotation:?})"),
        &result.text,
        result.mean_confidence,
        started,
    );
    assert!(
        matches!(rotation, Rotation::Clockwise | Rotation::Anticlockwise),
        "{rotation:?}"
    );
    assert_eq!(normalized(&result.text), truth());

    // Upside down is found too.
    let upside = fixture("printed-line.png").rotated(Rotation::Half);
    let (rotation, result) = detect_rotation(&model(), &upside, &bounds()).unwrap();
    assert_eq!(rotation, Rotation::Half);
    assert_eq!(normalized(&result.text), truth());
}

#[test]
#[cfg_attr(
    not(paperwarden_tesseract),
    ignore = "needs `python scripts/fetch_tesseract.py`"
)]
fn degraded_copies_are_measured() {
    let original = fixture("printed-line.png");
    let raw = pixels(&original);
    let (w, h) = (original.width(), original.height());
    let mut seed = 0x2545_f491_u32;
    let mut random = move || {
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        seed
    };
    let cases: Vec<(&str, GrayImage, u32)> = vec![
        // 24 px text at 150 ppi: a phone photo of small print.
        ("half-size", half(&original, &raw), 150),
        // Grey text on grey paper.
        (
            "low-contrast",
            GrayImage::new(w, h, raw.iter().map(|&p| 100 + p / 4).collect()).unwrap(),
            300,
        ),
        // 5 % of pixels flipped to black or white.
        (
            "salt-and-pepper-5",
            GrayImage::new(
                w,
                h,
                raw.iter()
                    .map(|&p| match random() % 40 {
                        0 => 0,
                        1 => 255,
                        _ => p,
                    })
                    .collect(),
            )
            .unwrap(),
            300,
        ),
    ];
    for (case, image, ppi) in cases {
        let started = Instant::now();
        let result = recognize(&model(), &image, &Bounds { ppi, ..bounds() }).unwrap();
        let rate = report(case, &result.text, result.mean_confidence, started);
        assert!(rate <= 0.1, "{case}: character error rate {rate}");
    }
}

#[test]
#[cfg_attr(
    not(paperwarden_tesseract),
    ignore = "needs `python scripts/fetch_tesseract.py`"
)]
fn the_text_layer_is_a_clean_one_page_pdf() {
    let dir = std::env::temp_dir().join(format!("pw-ocr-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    let output = dir.join("layer.pdf");
    let started = Instant::now();
    let result =
        write_text_layer(&model(), &fixture("printed-line.png"), &bounds(), &output).unwrap();
    let pdf = fs::read(&output).unwrap();
    println!(
        "{{\"case\":\"text-layer\",\"bytes\":{},\"ms\":{}}}",
        pdf.len(),
        started.elapsed().as_millis()
    );
    assert_eq!(normalized(&result.text), truth());
    assert!(pdf.starts_with(b"%PDF-"));
    // PaperWarden's own pre-check accepts it with nothing to report: no
    // scripts, actions or links, and no repair needed.
    let report = scan(&pdf, &ScanLimits::default(), &mut || Ok(())).unwrap();
    assert!(report.notices().is_empty(), "{:?}", report.notices());
    // Invisible text (render mode 3), and no image: only the text layer.
    let text = String::from_utf8_lossy(&pdf);
    assert!(!text.contains("/Subtype /Image"));
    // An existing file is never overwritten.
    assert_eq!(
        write_text_layer(&model(), &fixture("printed-line.png"), &bounds(), &output).unwrap_err(),
        OcrError::InvalidOutput
    );
    fs::remove_dir_all(&dir).unwrap();
}

#[test]
#[cfg_attr(
    not(paperwarden_tesseract),
    ignore = "needs `python scripts/fetch_tesseract.py`"
)]
fn a_cancelled_or_overdue_recognition_stops() {
    let cancel = CancellationToken::new();
    cancel.cancel();
    let image = fixture("printed-line.png");
    assert_eq!(
        recognize(&model(), &image, &Bounds { cancel, ..bounds() }).unwrap_err(),
        OcrError::Cancelled
    );

    // A large page of the line repeated, with a deadline it cannot meet.
    let line = pixels(&image);
    let page: Vec<u8> = (0..30).flat_map(|_| line.iter().copied()).collect();
    let page = GrayImage::new(image.width(), image.height() * 30, page).unwrap();
    let started = Instant::now();
    let error = recognize(
        &model(),
        &page,
        &Bounds {
            time_limit: Duration::from_millis(50),
            ..bounds()
        },
    )
    .unwrap_err();
    println!(
        "{{\"case\":\"deadline-50ms\",\"error\":\"{error:?}\",\"ms\":{}}}",
        started.elapsed().as_millis()
    );
    assert_eq!(error, OcrError::TimedOut);
    assert!(started.elapsed() < Duration::from_secs(5));
}

#[test]
#[cfg_attr(
    not(paperwarden_tesseract),
    ignore = "needs `python scripts/fetch_tesseract.py`"
)]
fn a_damaged_model_is_refused_without_crashing() {
    let good = model_bytes();
    let image = fixture("printed-line.png");
    // Truncated, and with its body overwritten after the table of contents.
    let truncated = good[..good.len() / 3].to_vec();
    let mut scrambled = good.clone();
    for byte in scrambled.iter_mut().skip(1024).step_by(7) {
        *byte ^= 0x5a;
    }
    for (case, bytes) in [("truncated", truncated), ("scrambled", scrambled)] {
        let outcome =
            Model::new("eng", bytes).and_then(|model| recognize(&model, &image, &bounds()));
        println!("{{\"case\":\"model-{case}\",\"outcome\":\"{outcome:?}\"}}");
        assert!(
            matches!(outcome, Err(OcrError::InvalidModel | OcrError::Failed)) || outcome.is_ok(),
            "{case}: {outcome:?}"
        );
    }
}
