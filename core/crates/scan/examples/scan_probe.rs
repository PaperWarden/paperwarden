//! Corrects one synthetic 12-megapixel photo and prints one JSON line: time
//! per step and peak memory. Used for the release-build measurements in
//! `docs/feasibility/evidence/PW-016/`. Takes no input, so the probe's size
//! is the pipeline's alone.
//!
//! ```sh
//! scan_probe
//! ```

#![allow(
    clippy::print_stdout,
    reason = "a command-line probe reports on stdout"
)]

use std::error::Error;
use std::time::Instant;

use paperwarden_scan::{enhance, find_page, project, rectify, rotate, skew_angle, Gray, Point};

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
    // An A4 page at 200 ppi with text-like bars.
    let (pw, ph) = (1654_u32, 2339_u32);
    let page: Vec<u8> = (0..ph)
        .flat_map(|y| {
            (0..pw).map(move |x| {
                let line = (y / 14) % 3 == 1 && (150..ph - 150).contains(&y);
                if line && (120..pw - 120).contains(&x) && (x / 9) % 7 != 0 {
                    25
                } else {
                    240
                }
            })
        })
        .collect();
    let page = Gray::new(pw, ph, page)?;
    // A 3000 x 4000 photo, the page in perspective and turned slightly.
    let corners = [
        Point { x: 520.0, y: 430.0 },
        Point {
            x: 2610.0,
            y: 560.0,
        },
        Point {
            x: 2790.0,
            y: 3620.0,
        },
        Point {
            x: 300.0,
            y: 3480.0,
        },
    ];
    let photo = project(&page, &corners, 3000, 4000, 70)?;

    let started = Instant::now();
    let found = find_page(&photo)?;
    let find_ms = started.elapsed().as_millis();
    let step = Instant::now();
    let flat = rectify(&photo, &found)?;
    let rectify_ms = step.elapsed().as_millis();
    let step = Instant::now();
    let skew = skew_angle(&flat, 10.0);
    let upright = rotate(&flat, skew);
    let skew_ms = step.elapsed().as_millis();
    let step = Instant::now();
    let page = enhance(&upright);
    let enhance_ms = step.elapsed().as_millis();
    let error = found
        .iter()
        .zip(&corners)
        .map(|(a, b)| (a.x - b.x).hypot(a.y - b.y))
        .fold(0.0, f64::max);
    println!(
        "{{\"photo\":[3000,4000],\"page\":[{},{}],\"corner_error_px\":{error:.1},\"skew\":{skew:.2},\"find_ms\":{find_ms},\"rectify_ms\":{rectify_ms},\"skew_ms\":{skew_ms},\"enhance_ms\":{enhance_ms},\"total_ms\":{},\"peak_rss_kib\":{}}}",
        page.width(),
        page.height(),
        started.elapsed().as_millis(),
        peak_rss_kib().map_or_else(|| "null".to_owned(), |kib| kib.to_string()),
    );
    Ok(())
}
