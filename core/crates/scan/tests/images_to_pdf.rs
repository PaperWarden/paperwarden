//! Images to PDF over the corpus's images (#121): every PNG and JPEG fixture
//! meets its outcome, and every PDF written passes PaperWarden's own
//! pre-check, as the app requires before keeping one.

#![cfg(test)]
#![allow(
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::indexing_slicing,
    reason = "test code"
)]

use std::fs;
use std::path::PathBuf;

use paperwarden_pdf_scan::{scan, ScanLimits};
use paperwarden_scan::pdf::{write_photo_pdf, Layout};
use paperwarden_scan::photo::Photo;
use paperwarden_scan::ScanError;

fn corpus(relative: &str) -> PathBuf {
    std::env::var_os("PAPERWARDEN_CORPUS")
        .map_or_else(
            || PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../tests/corpus"),
            PathBuf::from,
        )
        .join(relative)
}

fn to_pdf(relative: &str, layout: Layout) -> Result<Vec<u8>, ScanError> {
    let photo = Photo::decode(&fs::read(corpus(relative)).unwrap())?;
    let mut pdf = Vec::new();
    write_photo_pdf(photo, layout, &mut pdf).unwrap();
    scan(&pdf, &ScanLimits::default(), &mut || Ok(())).expect("passes the pre-check");
    Ok(pdf)
}

#[test]
fn every_image_fixture_meets_its_outcome() {
    for (fixture, size) in [
        ("conversion/png-to-pdf/input.png", "/Width 2 /Height 2"),
        ("valid/image/2x2.png", "/Width 2 /Height 2"),
        ("valid/image/8x8.jpg", "/Width 8 /Height 8"),
        ("ocr/printed-line.png", "/Width 1000 /Height 120"),
        ("ocr/printed-line-rotated-90.png", "/Width 120 /Height 1000"),
    ] {
        for layout in [Layout::Fit, Layout::A4, Layout::LETTER] {
            let pdf = to_pdf(fixture, layout).unwrap_or_else(|e| panic!("{fixture}: {e}"));
            let text = String::from_utf8_lossy(&pdf);
            assert!(text.contains(size), "{fixture}");
            assert!(text.contains("/Count 1"), "{fixture}");
        }
    }
    for fixture in [
        "malformed/image/bad-crc.png",
        "malformed/image/truncated.png",
    ] {
        assert_eq!(
            to_pdf(fixture, Layout::Fit),
            Err(ScanError::InvalidImage),
            "{fixture}"
        );
    }
    // Refused at the dimension bound, before a pixel buffer exists.
    assert_eq!(
        to_pdf("security/image/huge-dimensions.png", Layout::Fit),
        Err(ScanError::TooLarge)
    );
}

#[test]
fn a_png_keeps_its_colours_exactly() {
    // valid/image/2x2.png: red, green, blue, white.
    let photo = Photo::decode(&fs::read(corpus("valid/image/2x2.png")).unwrap()).unwrap();
    assert_eq!(photo.components(), 3);
    assert_eq!(
        photo.pixels(),
        [255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255]
    );
    let pdf = to_pdf("valid/image/2x2.png", Layout::Fit).unwrap();
    assert!(String::from_utf8_lossy(&pdf).contains("/DeviceRGB"));
}
