//! PDFium against the corpus. These tests need a PDFium library: fetch one
//! with `python scripts/fetch_pdfium.py <platform>` and set
//! `PAPERWARDEN_PDFIUM_LIB` to it. They are ignored by default and fail,
//! rather than pass, when run without the library:
//!
//! ```sh
//! PAPERWARDEN_PDFIUM_LIB=third_party/pdfium/linux-x64/lib/libpdfium.so \
//!   cargo test -p paperwarden-pdf -- --ignored
//! ```
//!
//! `PAPERWARDEN_CORPUS` overrides the corpus location (used on devices).

#![cfg(test)]

use paperwarden_core::engine::{EngineError, Interruption};
use paperwarden_core::validation::MagicBytes;
use paperwarden_core::{
    CancellationToken, Inert, JobError, JobId, JobLimits, JobRunner, Notice, Operation, Outcome,
};
use paperwarden_pdf::find::Query;
use paperwarden_pdf::{
    precheck, PdfEngine, PdfError, PpmVerifier, RenderProcessor, MAX_RENDER_PIXELS,
};
use paperwarden_pdf_scan::{ActiveContent, Damage, ScanLimits};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

// A phone-screen render must always fit the pixel cap.
const _: () = assert!(MAX_RENDER_PIXELS >= 1080 * 1920);

fn engine() -> &'static PdfEngine {
    let library = std::env::var_os("PAPERWARDEN_PDFIUM_LIB")
        .expect("set PAPERWARDEN_PDFIUM_LIB to a PDFium library (scripts/fetch_pdfium.py)");
    PdfEngine::load(Path::new(&library)).expect("load PDFium")
}

fn corpus(relative: &str) -> Vec<u8> {
    let root = std::env::var_os("PAPERWARDEN_CORPUS")
        .map(PathBuf::from)
        .unwrap_or_else(|| Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../tests/corpus"));
    std::fs::read(root.join(relative)).unwrap_or_else(|error| panic!("read {relative}: {error}"))
}

fn dark_pixels(rgba: &[u8]) -> usize {
    let (pixels, _) = rgba.as_chunks::<4>();
    pixels
        .iter()
        .filter(|[red, green, blue, _]| *red < 128 && *green < 128 && *blue < 128)
        .count()
}

#[test]
#[ignore = "needs PAPERWARDEN_PDFIUM_LIB; see the module docs"]
fn renders_and_extracts_the_one_page_fixture() {
    let bytes = corpus("valid/pdf/one-page.pdf");
    let document = engine().open(&bytes).expect("open");
    assert_eq!(document.page_count(), 1);
    assert_eq!(document.page_size(0).expect("size"), (300.0, 100.0));
    assert_eq!(document.text(0).expect("text").trim(), "PaperWarden corpus");

    let image = document.render(0, 600, 600).expect("render");
    assert_eq!((image.width, image.height), (600, 200));
    assert_eq!(image.rgba.len(), 600 * 200 * 4);
    let dark = dark_pixels(&image.rgba);
    assert!(dark > 100, "no text drawn ({dark} dark pixels)");
    assert!(
        dark < 600 * 200 / 4,
        "page not mostly white ({dark} dark pixels)"
    );
}

#[test]
#[ignore = "needs PAPERWARDEN_PDFIUM_LIB; see the module docs"]
fn reads_every_page_and_the_newest_revision() {
    let bytes = corpus("valid/pdf/two-pages-flate.pdf");
    let document = engine().open(&bytes).expect("open");
    assert_eq!(document.page_count(), 2);
    assert_eq!(document.text(0).expect("text").trim(), "Page one");
    assert_eq!(document.text(1).expect("text").trim(), "Page two");

    let bytes = corpus("valid/pdf/incremental-update.pdf");
    let document = engine().open(&bytes).expect("open");
    assert_eq!(
        document.text(0).expect("text").trim(),
        "PaperWarden corpus, revised"
    );

    let bytes = corpus("valid/pdf/many-pages-200.pdf");
    let document = engine().open(&bytes).expect("open");
    assert_eq!(document.page_count(), 200);
    assert_eq!(document.text(199).expect("text").trim(), "Page 200");
}

#[test]
#[ignore = "needs PAPERWARDEN_PDFIUM_LIB; see the module docs"]
fn renders_stay_inside_the_pixel_box() {
    let bytes = corpus("security/pdf/extreme-page-size.pdf");
    let document = engine().open(&bytes).expect("open");
    for page in 0..document.page_count() {
        match document.render(page, 1080, 1920) {
            Ok(image) => {
                assert!(
                    image.width <= 1080 && image.height <= 1920,
                    "{}x{}",
                    image.width,
                    image.height
                );
                assert_eq!(
                    image.rgba.len() as u64,
                    u64::from(image.width) * u64::from(image.height) * 4
                );
            }
            Err(PdfError::DegeneratePage | PdfError::Page(_)) => {}
            Err(other) => panic!("page {page}: unexpected {other:?}"),
        }
    }
    let bytes = corpus("valid/pdf/one-page.pdf");
    let document = engine().open(&bytes).expect("open");
    assert_eq!(
        document.render(0, 5000, 5000),
        Err(PdfError::RenderTooLarge)
    );
    assert_eq!(document.render(0, 0, 100), Err(PdfError::RenderTooLarge));
}

#[test]
#[ignore = "needs PAPERWARDEN_PDFIUM_LIB; see the module docs"]
fn malformed_and_hostile_files_finish_quickly() {
    for fixture in [
        "malformed/truncated.pdf",
        "malformed/pdf/bad-xref-offsets.pdf",
        "malformed/pdf/no-eof-marker.pdf",
        "malformed/pdf/header-only.pdf",
        "security/pdf/javascript-openaction.pdf",
        "security/pdf/launch-and-uri-actions.pdf",
        "security/pdf/xref-prev-loop.pdf",
        "security/pdf/deep-nesting.pdf",
        "security/pdf/flate-bomb.pdf",
        "security/pdf/stream-length-overflow.pdf",
    ] {
        let bytes = corpus(fixture);
        let started = Instant::now();
        if let Ok(document) = engine().open(&bytes) {
            for page in 0..document.page_count().min(5) {
                let _ = document.render(page, 512, 512);
                let _ = document.text(page);
            }
        }
        let elapsed = started.elapsed();
        assert!(
            elapsed < Duration::from_secs(10),
            "{fixture} took {elapsed:?}"
        );
    }
    let bytes = corpus("malformed/pdf/header-only.pdf");
    assert!(matches!(engine().open(&bytes), Err(PdfError::Open(_))));
}

fn job_root(name: &str) -> PathBuf {
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("clock")
        .as_nanos();
    std::env::temp_dir().join(format!(
        "paperwarden-pdf-{name}-{}-{nonce}",
        std::process::id()
    ))
}

#[test]
#[ignore = "needs PAPERWARDEN_PDFIUM_LIB; see the module docs"]
fn renders_through_the_isolated_job_runner() {
    let root = job_root("runner");
    std::fs::create_dir_all(&root).expect("root");
    let input = root.join("input.pdf");
    std::fs::write(&input, corpus("valid/pdf/one-page.pdf")).expect("write input");

    let processor = RenderProcessor::new(engine(), 600, 600);
    let validator = MagicBytes::new(0, b"%PDF-");
    let operation = Operation {
        validator: &validator,
        processor: &processor,
        verifier: &PpmVerifier,
    };
    let limits = JobLimits::new(64 << 20, 64 << 20, Duration::from_secs(30)).expect("limits");
    let runner = JobRunner::new(root.join("jobs"), limits);

    let mut ready = runner
        .run(
            JobId::new("pdf-1").expect("id"),
            &input,
            &operation,
            &CancellationToken::new(),
        )
        .expect("job ready");
    assert_eq!(
        ready.output_len(),
        ("P6\n600 200\n255\n".len() + 600 * 200 * 3) as u64
    );
    ready.export_to(&root.join("page.ppm")).expect("export");
    assert_eq!(ready.finish().outcome, Outcome::Exported);
    assert_eq!(processor.stats().pages, 1);

    std::fs::write(&input, corpus("malformed/pdf/header-only.pdf")).expect("write input");
    let report = runner
        .run(
            JobId::new("pdf-2").expect("id"),
            &input,
            &operation,
            &CancellationToken::new(),
        )
        .expect_err("malformed PDF must fail");
    assert_eq!(
        report.outcome,
        Outcome::Stopped(JobError::EngineFailed("the PDF has no content"))
    );

    // The pre-check stops the bomb before PDFium inflates it.
    std::fs::write(&input, corpus("security/pdf/flate-bomb.pdf")).expect("write input");
    let report = runner
        .run(
            JobId::new("pdf-3").expect("id"),
            &input,
            &operation,
            &CancellationToken::new(),
        )
        .expect_err("the bomb must be stopped");
    assert!(
        matches!(report.outcome, Outcome::Stopped(JobError::LimitExceeded(_))),
        "{:?}",
        report.outcome
    );
    assert_eq!(processor.stats().pages, 0, "PDFium never opened the bomb");

    // A recoverable file renders, and the damage is recorded for the warning.
    std::fs::write(&input, corpus("malformed/pdf/bad-xref-offsets.pdf")).expect("write input");
    let ready = runner
        .run(
            JobId::new("pdf-4").expect("id"),
            &input,
            &operation,
            &CancellationToken::new(),
        )
        .expect("repairable PDF renders");
    assert_eq!(ready.notices(), [Notice::Repaired]);
    let _ = ready.finish();
    let damage = processor.stats().precheck.expect("pre-check ran").damage;
    assert_eq!(damage, vec![Damage::CrossReference]);

    // Active content renders inert, and the user is told what was not run.
    std::fs::write(&input, corpus("security/pdf/launch-and-uri-actions.pdf")).expect("write input");
    let ready = runner
        .run(
            JobId::new("pdf-5").expect("id"),
            &input,
            &operation,
            &CancellationToken::new(),
        )
        .expect("PDF with actions renders");
    assert_eq!(
        ready.finish().notices,
        [
            Notice::NotRun(Inert::LaunchActions),
            Notice::NotRun(Inert::WebLinks)
        ]
    );
    assert_eq!(
        std::fs::read_dir(root.join("jobs")).expect("jobs").count(),
        0,
        "workspace left behind"
    );
    std::fs::remove_dir_all(&root).expect("cleanup");
}

#[test]
#[ignore = "needs PAPERWARDEN_PDFIUM_LIB; see the module docs"]
fn renders_in_process_like_the_service_for_ios() {
    use paperwarden_pdf::service::{
        render_in_process, split_rendered, ServiceRequest, ServiceStatus, DEFAULT_MEMORY_BUDGET,
    };
    let library = std::env::var_os("PAPERWARDEN_PDFIUM_LIB")
        .expect("set PAPERWARDEN_PDFIUM_LIB to a PDFium library (scripts/fetch_pdfium.py)");
    let request = |page| ServiceRequest {
        page,
        max_width: 600,
        max_height: 600,
        max_input_bytes: 64 << 20,
        max_output_bytes: 64 << 20,
        time_limit: Duration::from_secs(30),
        memory_budget: DEFAULT_MEMORY_BUDGET,
    };
    // The same process renders job after job: nothing is confined.
    let input = corpus("valid/pdf/two-pages-flate.pdf");
    for (page, text) in [(0, "Page one"), (1, "Page two")] {
        let mut answer = Vec::new();
        let status =
            render_in_process(Path::new(&library), &input[..], &mut answer, &request(page));
        assert_eq!(status, ServiceStatus::Rendered);
        let rendered = split_rendered(&answer).expect("a well-formed answer");
        assert_eq!(rendered.page_count, 2);
        assert_eq!(rendered.text.trim(), text);
        assert!(rendered.ppm.starts_with(b"P6\n"));
    }
    let mut answer = Vec::new();
    assert_eq!(
        render_in_process(Path::new(&library), &input[..], &mut answer, &request(2)),
        ServiceStatus::OutsideDocument
    );
    // The output limit holds in process too.
    let small = ServiceRequest {
        max_output_bytes: 64,
        ..request(0)
    };
    assert_eq!(
        render_in_process(Path::new(&library), &input[..], &mut Vec::new(), &small),
        ServiceStatus::OutputTooLarge
    );
}

#[test]
fn missing_library_is_reported_not_panicked() {
    // Only meaningful before any test bound PDFium in this process; binding
    // succeeds once and is then shared, so skip when already loaded.
    if std::env::var_os("PAPERWARDEN_PDFIUM_LIB").is_some() {
        return;
    }
    let missing = PdfEngine::load(Path::new("/nonexistent/libpdfium.so"));
    assert!(matches!(missing, Err(PdfError::Library(_))));
}

#[test]
fn precheck_maps_limits_interruptions_and_findings() {
    let limits = ScanLimits::default();
    let bomb = corpus("security/pdf/flate-bomb.pdf");
    assert!(matches!(
        precheck(&bomb, &limits, || Ok(())),
        Err(EngineError::LimitExceeded(_))
    ));
    let pages = corpus("valid/pdf/many-pages-200.pdf");
    assert!(matches!(
        precheck(&pages, &limits, || Err(Interruption::TimedOut)),
        Err(EngineError::Interrupted(Interruption::TimedOut))
    ));
    let script = corpus("security/pdf/javascript-openaction.pdf");
    let report = precheck(&script, &limits, || Ok(())).expect("allowed");
    assert_eq!(report.active_content, vec![ActiveContent::JavaScript]);
    assert!(matches!(
        precheck(
            b"%PDF-1.7
",
            &limits,
            || Ok(())
        ),
        Err(EngineError::Failed("the PDF has no content"))
    ));
}

/// A PDF with one page for each of `pages`: extra page entries and what the
/// page says, in 18-point Helvetica at (10, 50).
fn words_pdf(pages: &[(&str, &str)]) -> Vec<u8> {
    use std::fmt::Write;
    let kids: Vec<String> = (0..pages.len())
        .map(|i| format!("{} 0 R", 4 + 2 * i))
        .collect();
    let mut objects = vec![
        "<< /Type /Catalog /Pages 2 0 R >>".to_owned(),
        format!(
            "<< /Type /Pages /Kids [{}] /Count {} >>",
            kids.join(" "),
            pages.len()
        ),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>".to_owned(),
    ];
    for (i, (shape, words)) in pages.iter().enumerate() {
        let content = if words.is_empty() {
            String::new()
        } else {
            format!("BT /F1 18 Tf 10 50 Td ({words}) Tj ET")
        };
        objects.push(format!(
            "<< /Type /Page /Parent 2 0 R {shape} /Resources << /Font << /F1 3 0 R >> >> \
             /Contents {} 0 R >>",
            5 + 2 * i
        ));
        objects.push(format!(
            "<< /Length {} >>\nstream\n{content}\nendstream",
            content.len()
        ));
    }
    let mut out = String::from("%PDF-1.7\n");
    let mut offsets = Vec::new();
    for (i, body) in objects.iter().enumerate() {
        offsets.push(out.len());
        write!(out, "{} 0 obj\n{body}\nendobj\n", i + 1).unwrap();
    }
    let xref = out.len();
    write!(out, "xref\n0 {}\n0000000000 65535 f \n", offsets.len() + 1).unwrap();
    for offset in &offsets {
        writeln!(out, "{offset:010} 00000 n ").unwrap();
    }
    write!(
        out,
        "trailer\n<< /Size {} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n",
        offsets.len() + 1
    )
    .unwrap();
    out.into_bytes()
}

/// Every dark pixel of a page must be inside a find's boxes: that is what a
/// redaction made from them has to cover.
#[test]
#[ignore = "needs PAPERWARDEN_PDFIUM_LIB; see the module docs"]
fn finds_cover_the_text_as_it_is_shown() {
    let bytes = words_pdf(&[
        ("/MediaBox [0 0 400 200]", "jo@example.com"),
        ("/MediaBox [0 0 400 200] /Rotate 90", "jo@example.com"),
        (
            "/MediaBox [0 0 600 400] /CropBox [5 20 305 180] /Rotate 180",
            "jo@example.com",
        ),
        ("/MediaBox [0 0 400 200]", ""),
    ]);
    let document = engine().open(&bytes).expect("open");
    let found = document
        .find(&Query::Sensitive, &mut || true)
        .expect("searched");
    assert_eq!((found.page_count, found.pages_without_text), (4, 1));
    let pages: Vec<u32> = found.finds.iter().map(|find| find.page).collect();
    assert_eq!(pages, [0, 1, 2]);
    for find in &found.finds {
        assert_eq!(find.text, "jo@example.com");
        assert_eq!(find.areas.len(), 1);
        let area = find.areas[0];
        let image = document.render(find.page, 800, 800).expect("render");
        let (left, top) = (f64::from(area.left), f64::from(area.top));
        let (right, bottom) = (left + f64::from(area.width), top + f64::from(area.height));
        let (mut dark, mut outside) = (0, 0);
        for (i, pixel) in image.rgba.as_chunks::<4>().0.iter().enumerate() {
            if pixel[0] >= 128 {
                continue;
            }
            dark += 1;
            let i = u32::try_from(i).unwrap();
            let x = f64::from(i % image.width) * 65535.0 / f64::from(image.width);
            let y = f64::from(i / image.width) * 65535.0 / f64::from(image.height);
            // One pixel of slack: the drawing is anti-aliased.
            let slack = 65535.0 / f64::from(image.width.min(image.height));
            if x < left - slack || x > right + slack || y < top - slack || y > bottom + slack {
                outside += 1;
            }
        }
        assert!(dark > 100, "page {} has no text", find.page);
        assert_eq!(outside, 0, "page {}: text outside {area:?}", find.page);
        assert!(
            u64::from(area.width) * u64::from(area.height) < 65535 * 65535 / 3,
            "page {}: the box is most of the page",
            find.page
        );
    }
    let words = document
        .find(&Query::Words("EXAMPLE".into()), &mut || true)
        .expect("searched");
    assert_eq!(words.finds.len(), 3);
    assert_eq!(document.find(&Query::Sensitive, &mut || false), None);
}
