//! Loading PDFium from several threads at once. On its own, because the
//! library is loaded once per process. See `render.rs` for how to run it.

#![cfg(test)]

use paperwarden_pdf::PdfEngine;
use std::path::Path;
use std::sync::Barrier;
use std::time::{Duration, Instant};

const THREADS: u32 = 200;

#[test]
#[ignore = "needs PAPERWARDEN_PDFIUM_LIB; see render.rs"]
fn loads_during_the_first_one_all_succeed() {
    let library = std::env::var_os("PAPERWARDEN_PDFIUM_LIB")
        .expect("set PAPERWARDEN_PDFIUM_LIB to a PDFium library (scripts/fetch_pdfium.py)");
    let library = Path::new(&library);
    let start = Barrier::new(THREADS as usize);
    std::thread::scope(|scope| {
        let loads: Vec<_> = (0..THREADS)
            .map(|thread| {
                let start = &start;
                scope.spawn(move || {
                    start.wait();
                    // One after another, so that some ask while the first
                    // load is ending, not only when it starts.
                    let from = Instant::now();
                    while from.elapsed() < Duration::from_micros(20) * thread {
                        std::thread::yield_now();
                    }
                    PdfEngine::load(library).map(drop)
                })
            })
            .collect();
        for load in loads {
            load.join().expect("join").expect("load PDFium");
        }
    });
}
