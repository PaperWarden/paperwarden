//! Recognises one PNG and prints one JSON line: rotation, text, confidence,
//! timings and peak memory. Used for the release-build measurements in
//! `docs/feasibility/evidence/PW-015/`.
//!
//! ```sh
//! ocr_probe <eng.traineddata> <image.png> [ppi]
//! ```
//!
//! Run one process per image so peak memory (`VmHWM` on Linux and Android)
//! is per image.

#![allow(
    clippy::print_stdout,
    clippy::print_stderr,
    reason = "a command-line probe reports on stdout"
)]

use std::error::Error;
use std::time::{Duration, Instant};

use paperwarden_core::CancellationToken;
use paperwarden_ocr::{detect_rotation, Bounds, GrayImage, Model};

#[cfg(any(target_os = "linux", target_os = "android"))]
fn peak_rss_kib() -> Option<u64> {
    let status = std::fs::read_to_string("/proc/self/status").ok()?;
    let line = status.lines().find(|line| line.starts_with("VmHWM:"))?;
    line.split_whitespace().nth(1)?.parse().ok()
}

#[cfg(not(any(target_os = "linux", target_os = "android")))]
fn peak_rss_kib() -> Option<u64> {
    None
}

fn main() -> Result<(), Box<dyn Error>> {
    let args: Vec<String> = std::env::args().collect();
    let (Some(model), Some(image)) = (args.get(1), args.get(2)) else {
        eprintln!("usage: ocr_probe <eng.traineddata> <image.png> [ppi]");
        return Ok(());
    };
    let ppi = args.get(3).and_then(|ppi| ppi.parse().ok()).unwrap_or(300);
    let started = Instant::now();
    let model = Model::new("eng", std::fs::read(model)?)?;
    let image = GrayImage::from_png(&std::fs::read(image)?)?;
    let decoded = started.elapsed();
    let bounds = Bounds {
        ppi,
        time_limit: Duration::from_secs(60),
        cancel: CancellationToken::new(),
    };
    let (rotation, recognition) = detect_rotation(&model, &image, &bounds)?;
    let text = recognition
        .text
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    println!(
        "{{\"rotation\":\"{rotation:?}\",\"text\":{text:?},\"confidence\":{},\"decode_ms\":{},\"total_ms\":{},\"peak_rss_kib\":{}}}",
        recognition.mean_confidence,
        decoded.as_millis(),
        started.elapsed().as_millis(),
        peak_rss_kib().map_or_else(|| "null".to_owned(), |kib| kib.to_string()),
    );
    Ok(())
}
