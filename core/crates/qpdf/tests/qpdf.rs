//! qpdf against the corpus (PW-012). These tests need qpdf built in: fetch
//! its sources with `python scripts/fetch_qpdf.py`. They are ignored by
//! default and fail, rather than pass, when run without qpdf:
//!
//! ```sh
//! python scripts/fetch_qpdf.py
//! cargo test -p paperwarden-qpdf -- --ignored
//! ```
//!
//! `PAPERWARDEN_CORPUS` overrides the corpus location (used on devices), and
//! `PAPERWARDEN_EVIDENCE` names a file to write one JSON line per fixture to.

#![cfg(test)]

use paperwarden_core::validation::MagicBytes;
use paperwarden_core::Inert;
use paperwarden_core::{
    CancellationToken, JobError, JobId, JobLimits, JobRunner, Notice, Operation, Outcome,
};
use paperwarden_pdf_scan::{scan, ActiveContent, HiddenData, Report, ScanError, ScanLimits};
use paperwarden_qpdf::form::{split_form, Answer, Field, FieldKind};
use paperwarden_qpdf::service::{
    transform_job, transform_job_drawing, transform_job_many, JobBounds, Pages, ServiceStatus,
};
use paperwarden_qpdf::{
    available, check, limit_in_effect, merge_bytes, page_count, transform, transform_bytes, Clean,
    CompressLevel, Drawing, Ink, PageRange, Placement, QpdfError, QpdfProcessor, Redaction,
    Rotation, Signature, Transform, Transformed, LIMITS,
};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::{Duration, Instant};

const NEEDS_QPDF: &str = "needs qpdf built in; run python scripts/fetch_qpdf.py";

fn corpus_root() -> PathBuf {
    std::env::var_os("PAPERWARDEN_CORPUS")
        .map(PathBuf::from)
        .unwrap_or_else(|| Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../tests/corpus"))
}

fn corpus(relative: &str) -> PathBuf {
    corpus_root().join(relative)
}

/// A fresh directory for one test.
fn scratch(name: &str) -> PathBuf {
    static NEXT: AtomicU32 = AtomicU32::new(0);
    let dir = std::env::temp_dir().join(format!(
        "pw-qpdf-{name}-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    dir
}

fn require_qpdf() {
    assert!(available(), "{NEEDS_QPDF}");
}

fn run_job(
    input: &Path,
    transform: Transform,
    jobs: &Path,
    destination: &Path,
) -> Result<Vec<Notice>, JobError> {
    run_many_job(&[input], transform, jobs, destination)
}

fn run_many_job(
    inputs: &[&Path],
    transform: Transform,
    jobs: &Path,
    destination: &Path,
) -> Result<Vec<Notice>, JobError> {
    let processor = QpdfProcessor::new(transform);
    let validator = MagicBytes::new(0, b"%PDF-");
    let operation = Operation {
        validator: &validator,
        processor: &processor,
        verifier: &processor,
    };
    let limits = JobLimits::new(64 << 20, 64 << 20, Duration::from_secs(60)).unwrap();
    let runner = JobRunner::new(jobs, limits);
    let id = JobId::new("qpdf-job").unwrap();
    match runner.run_many(id, inputs, &operation, &CancellationToken::new()) {
        Ok(mut ready) => {
            ready.export_to(destination)?;
            let report = ready.finish();
            assert_eq!(report.outcome, Outcome::Exported);
            Ok(report.notices)
        }
        Err(report) => match report.outcome {
            Outcome::Stopped(error) => Err(error),
            other => panic!("job ended as {other:?}"),
        },
    }
}

fn no_workspace(jobs: &Path) {
    let left: Vec<_> = fs::read_dir(jobs)
        .map(|entries| entries.filter_map(Result::ok).map(|e| e.path()).collect())
        .unwrap_or_default();
    assert!(left.is_empty(), "workspaces left behind: {left:?}");
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn paperwardens_limits_replace_qpdfs_unbounded_defaults() {
    require_qpdf();
    for &(limit, value) in LIMITS {
        assert_eq!(limit_in_effect(limit), Some(value), "{limit:?}");
    }
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn every_corpus_pdf_meets_its_outcome_through_a_qpdf_job() {
    require_qpdf();
    let manifest: serde_like::Manifest = serde_like::read(&corpus("manifest.json"));
    let dir = scratch("corpus");
    let jobs = dir.join("jobs");
    let mut evidence =
        std::env::var_os("PAPERWARDEN_EVIDENCE").map(|path| fs::File::create(path).unwrap());
    let mut failures = Vec::new();
    for fixture in manifest.pdf_fixtures() {
        let input = corpus(&fixture.path);
        let destination = dir.join(format!("{}.pdf", fixture.path.replace('/', "_")));
        let started = Instant::now();
        let job = run_job(&input, Transform::Rewrite, &jobs, &destination);
        let job_ms = started.elapsed().as_millis();
        // qpdf alone, without the pre-check: what it does with hostile input.
        let started = Instant::now();
        let direct = transform(&input, &dir.join("direct.pdf"), &Transform::Rewrite);
        let direct_ms = started.elapsed().as_millis();
        let _ = fs::remove_file(dir.join("direct.pdf"));
        let checked = check(&input, None);

        let result = match &job {
            Ok(notices) if notices.contains(&Notice::Repaired) => "repaired".to_owned(),
            Ok(notices) if notices.is_empty() => "rewritten".to_owned(),
            Ok(_) => "rewritten, flagged".to_owned(),
            Err(error) => format!("stopped: {error}"),
        };
        let line = format!(
            "{{\"fixture\":\"{}\",\"outcome\":\"{}\",\"job\":\"{}\",\"job_ms\":{},\"qpdf_alone\":\"{:?}\",\"qpdf_ms\":{},\"check\":\"{:?}\"}}",
            fixture.path, fixture.outcome, result, job_ms, direct, direct_ms, checked
        );
        if let Some(file) = evidence.as_mut() {
            writeln!(file, "{line}").unwrap();
        }
        let ok = match fixture.outcome.as_str() {
            "accept" => matches!(&job, Ok(notices) if notices.is_empty()),
            "repair" => matches!(&job, Ok(notices) if notices.contains(&Notice::Repaired)),
            // qpdf keeps structure, scripts included; the pre-check flags them.
            "neutralize" => matches!(&job, Ok(notices) if !notices.is_empty()),
            // Refused by a bound, or handled within it.
            "bound" => matches!(&job, Ok(_) | Err(JobError::LimitExceeded(_))),
            "reject" => job.is_err(),
            _ => false,
        };
        if !ok {
            failures.push(line);
        }
        assert!(job_ms < 10_000, "{} took {job_ms} ms", fixture.path);
        no_workspace(&jobs);
    }
    assert!(failures.is_empty(), "{failures:#?}");
    fs::remove_dir_all(&dir).unwrap();
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn pages_are_rotated_extracted_and_merged() {
    require_qpdf();
    let dir = scratch("pages");
    let jobs = dir.join("jobs");
    let many = corpus("valid/pdf/many-pages-200.pdf");
    assert_eq!(page_count(&many, None), Ok(200));

    let extracted = dir.join("extracted.pdf");
    let range = PageRange {
        first: 10,
        last: Some(12),
    };
    run_job(
        &many,
        Transform::Extract { pages: range },
        &jobs,
        &extracted,
    )
    .unwrap();
    assert_eq!(page_count(&extracted, None), Ok(3));

    let rotated = dir.join("rotated.pdf");
    let rotate = Transform::Rotate {
        rotation: Rotation::Quarter,
        pages: PageRange::ALL,
    };
    run_job(&extracted, rotate, &jobs, &rotated).unwrap();
    assert_eq!(page_count(&rotated, None), Ok(3));
    let bytes = fs::read(&rotated).unwrap();
    assert_eq!(
        bytes.windows(10).filter(|w| w == b"/Rotate 90").count(),
        3,
        "every page carries the rotation"
    );

    // Merging two inputs, outside the job runner (it stages one input).
    let merged = dir.join("merged.pdf");
    let others = vec![corpus("valid/pdf/two-pages-flate.pdf")];
    let outcome = transform(
        &corpus("valid/pdf/one-page.pdf"),
        &merged,
        &Transform::Merge { others },
    );
    assert!(outcome.is_ok(), "{outcome:?}");
    assert_eq!(page_count(&merged, None), Ok(3));

    // A range past the end is refused before qpdf writes anything.
    let past = Transform::Extract {
        pages: PageRange {
            first: 199,
            last: Some(201),
        },
    };
    let error = run_job(&many, past, &jobs, &dir.join("past.pdf")).unwrap_err();
    assert!(matches!(error, JobError::EngineFailed(_)), "{error:?}");
    no_workspace(&jobs);
    fs::remove_dir_all(&dir).unwrap();
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn encryption_round_trips_and_needs_the_password() {
    require_qpdf();
    let dir = scratch("crypt");
    let jobs = dir.join("jobs");
    let original = corpus("valid/pdf/two-pages-flate.pdf");
    let encrypted = dir.join("encrypted.pdf");
    // Passwords made at run time, never written into the test.
    let user = format!("user-{:x}", std::process::id() ^ 0x5a5a);
    let owner = format!("owner-{:x}", std::process::id() ^ 0xa5a5);
    let wrong = format!("not-{user}");
    let encrypt = Transform::Encrypt {
        user: user.clone(),
        owner: owner.clone(),
    };
    run_job(&original, encrypt, &jobs, &encrypted).unwrap();

    // AES-256 (revision 6); nothing opens it without a password.
    let bytes = fs::read(&encrypted).unwrap();
    assert!(bytes.windows(4).any(|w| w == b"/R 6"), "revision 6");
    assert!(bytes.windows(6).any(|w| w == b"/AESV3"), "AES-256");
    assert_eq!(page_count(&encrypted, None), Err(QpdfError::Failed));
    assert_eq!(page_count(&encrypted, Some(&wrong)), Err(QpdfError::Failed));
    assert_eq!(page_count(&encrypted, Some(&user)), Ok(2));
    assert_eq!(page_count(&encrypted, Some(&owner)), Ok(2));
    // PaperWarden's pre-check cannot measure it without the password.
    assert_eq!(
        scan(&bytes, &ScanLimits::default(), &mut || Ok(())).map(drop),
        Err(ScanError::PasswordRequired)
    );

    let mistaken = Transform::Decrypt {
        password: wrong.clone(),
    };
    assert!(run_job(&encrypted, mistaken, &jobs, &dir.join("wrong.pdf")).is_err());
    assert!(!dir.join("wrong.pdf").exists());

    let decrypted = dir.join("decrypted.pdf");
    let decrypt = Transform::Decrypt {
        password: user.clone(),
    };
    run_job(&encrypted, decrypt, &jobs, &decrypted).unwrap();
    assert_eq!(page_count(&decrypted, None), Ok(2));
    let plain = fs::read(&decrypted).unwrap();
    assert!(!plain.windows(8).any(|w| w == b"/Encrypt"));
    assert!(scan(&plain, &ScanLimits::default(), &mut || Ok(())).is_ok());
    // The password never reaches the output.
    assert!(!plain.windows(user.len()).any(|w| w == user.as_bytes()));
    no_workspace(&jobs);
    fs::remove_dir_all(&dir).unwrap();
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn malformed_input_is_a_typed_error_and_never_writes_an_output() {
    require_qpdf();
    let dir = scratch("malformed");
    let output = dir.join("out.pdf");
    let mut cases: Vec<(String, Vec<u8>)> = vec![
        ("empty".into(), Vec::new()),
        ("not a pdf".into(), b"MZ\x90\x00 an executable".to_vec()),
        ("header only".into(), b"%PDF-1.7\n".to_vec()),
        (
            "garbage".into(),
            (0..=255u8).cycle().take(64 << 10).collect(),
        ),
    ];
    let one_page = fs::read(corpus("valid/pdf/one-page.pdf")).unwrap();
    // Every prefix of a valid file: truncation at any point.
    for cut in (0..one_page.len()).step_by(one_page.len() / 16 + 1) {
        cases.push((format!("cut at {cut}"), one_page[..cut].to_vec()));
    }
    for (name, bytes) in cases {
        let input = dir.join("input.pdf");
        fs::write(&input, &bytes).unwrap();
        let _ = fs::remove_file(&output);
        let started = Instant::now();
        let result = transform(&input, &output, &Transform::Rewrite);
        assert!(started.elapsed() < Duration::from_secs(5), "{name}");
        match result {
            Err(QpdfError::Failed) => {}
            // qpdf may recover a cut file; what it writes must then open.
            Ok(_) => assert!(page_count(&output, None).is_ok(), "{name}"),
            Err(other) => panic!("{name}: {other:?}"),
        }
    }
    fs::remove_dir_all(&dir).unwrap();
}

/// Merging the job's staged inputs (#82): `others` stays empty, since the
/// job runner stages every document.
fn merge() -> Transform {
    Transform::Merge { others: Vec::new() }
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn merge_runs_as_a_job_over_every_staged_input() {
    require_qpdf();
    let dir = scratch("merge-job");
    let jobs = dir.join("jobs");
    let one = corpus("valid/pdf/one-page.pdf");
    let two = corpus("valid/pdf/two-pages-flate.pdf");
    let many = corpus("valid/pdf/many-pages-200.pdf");

    let merged = dir.join("merged.pdf");
    let notices = run_many_job(&[&one, &two, &many], merge(), &jobs, &merged).unwrap();
    assert!(notices.is_empty(), "{notices:?}");
    // The page count is the sum of the inputs'.
    assert_eq!(page_count(&merged, None), Ok(1 + 2 + 200));
    no_workspace(&jobs);

    // Each input is pre-checked: notices from any of them travel with the
    // result.
    let scripted = corpus("security/pdf/javascript-openaction.pdf");
    let flagged = dir.join("flagged.pdf");
    let notices = run_many_job(&[&one, &scripted], merge(), &jobs, &flagged).unwrap();
    assert!(
        notices.contains(&Notice::NotRun(Inert::Scripts)),
        "{notices:?}"
    );
    assert_eq!(
        page_count(&flagged, None),
        Ok(1 + page_count(&scripted, None).unwrap())
    );
    no_workspace(&jobs);
    fs::remove_dir_all(&dir).unwrap();
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn a_bad_input_anywhere_stops_a_merge() {
    require_qpdf();
    let dir = scratch("merge-bad");
    let jobs = dir.join("jobs");
    let one = corpus("valid/pdf/one-page.pdf");
    let not_pdf = dir.join("not-a.pdf");
    fs::write(&not_pdf, b"MZ an executable named like a PDF").unwrap();
    let bomb = corpus("security/pdf/flate-bomb.pdf");

    // The second input is not a PDF: refused by content, before qpdf.
    let error = run_many_job(&[&one, &not_pdf], merge(), &jobs, &dir.join("a.pdf")).unwrap_err();
    assert!(matches!(error, JobError::InputRejected(_)), "{error:?}");
    // The second input is a bomb: the pre-check refuses it.
    let error = run_many_job(&[&one, &bomb], merge(), &jobs, &dir.join("b.pdf")).unwrap_err();
    assert!(matches!(error, JobError::LimitExceeded(_)), "{error:?}");
    // One document is not a merge.
    let error = run_many_job(&[&one], merge(), &jobs, &dir.join("c.pdf")).unwrap_err();
    assert!(matches!(error, JobError::EngineFailed(_)), "{error:?}");
    // Paths in `others` are never read inside a job: only staged inputs.
    let outside = Transform::Merge {
        others: vec![one.clone()],
    };
    let error = run_many_job(&[&one, &one], outside, &jobs, &dir.join("d.pdf")).unwrap_err();
    assert!(matches!(error, JobError::EngineFailed(_)), "{error:?}");
    for name in ["a.pdf", "b.pdf", "c.pdf", "d.pdf"] {
        assert!(!dir.join(name).exists(), "{name}");
    }
    no_workspace(&jobs);
    fs::remove_dir_all(&dir).unwrap();
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn merging_in_memory_appends_every_page_in_order() {
    require_qpdf();
    let one = fs::read(corpus("valid/pdf/one-page.pdf")).unwrap();
    let two = fs::read(corpus("valid/pdf/two-pages-flate.pdf")).unwrap();
    let merged = merge_bytes(&[two.as_slice(), &one, &two], u64::MAX).unwrap();
    assert_eq!(merged.pages, 5);
    // The one-page document's text sits between the two others.
    let dir = scratch("merge-order");
    let path = dir.join("merged.pdf");
    fs::write(&path, &merged.bytes).unwrap();
    assert_eq!(page_count(&path, None), Ok(5));
    assert_eq!(
        merge_bytes(&[one.as_slice()], u64::MAX).map(|t| t.pages),
        Err(QpdfError::InvalidArgument(
            "merging needs at least two PDFs"
        ))
    );
    assert_eq!(
        merge_bytes(&[one.as_slice(), b"not a pdf"], u64::MAX).map(|t| t.pages),
        Err(QpdfError::Failed)
    );
    assert_eq!(
        merge_bytes(&[one.as_slice(), &two], 64).map(|t| t.pages),
        Err(QpdfError::OutputTooLarge)
    );
    fs::remove_dir_all(&dir).unwrap();
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn the_service_merges_its_inputs_in_order() {
    require_qpdf();
    let one = fs::read(corpus("valid/pdf/one-page.pdf")).unwrap();
    let two = fs::read(corpus("valid/pdf/two-pages-flate.pdf")).unwrap();
    let spec = merge().encode().unwrap();
    let later = || Instant::now() + Duration::from_secs(30);

    let mut output = Vec::new();
    let status = transform_job_many(
        vec![&one[..], &two[..], &one[..]],
        &mut output,
        &spec,
        &bounds(),
        later(),
    );
    assert_eq!(status, ServiceStatus::Transformed);
    let merged = transform_bytes(&output, &Transform::Rewrite, u64::MAX).unwrap();
    assert_eq!(merged.pages, 4);

    // The inputs share the input limit.
    let tight = JobBounds {
        max_input_bytes: (one.len() + two.len() - 1) as u64,
        ..bounds()
    };
    let mut output = Vec::new();
    let status = transform_job_many(
        vec![&one[..], &two[..]],
        &mut output,
        &spec,
        &tight,
        later(),
    );
    assert_eq!(status, ServiceStatus::InputTooLarge);
    assert!(output.is_empty());

    // A second input qpdf cannot read fails the merge; nothing is written.
    let mut output = Vec::new();
    let status = transform_job_many(
        vec![&one[..], &b"MZ not a pdf"[..]],
        &mut output,
        &spec,
        &bounds(),
        later(),
    );
    assert_eq!(status, ServiceStatus::TransformFailed);
    assert!(output.is_empty());
}

fn count(haystack: &[u8], needle: &[u8]) -> usize {
    haystack
        .windows(needle.len())
        .filter(|w| *w == needle)
        .count()
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn every_transform_runs_in_memory() {
    require_qpdf();
    let dir = scratch("memory");
    let many = fs::read(corpus("valid/pdf/many-pages-200.pdf")).unwrap();
    let two = fs::read(corpus("valid/pdf/two-pages-flate.pdf")).unwrap();

    let rewritten = transform_bytes(&two, &Transform::Rewrite, u64::MAX).unwrap();
    assert_eq!(rewritten.pages, 2);
    assert!(rewritten.bytes.starts_with(b"%PDF-"));

    let range = PageRange {
        first: 10,
        last: Some(12),
    };
    let extracted = transform_bytes(&many, &Transform::Extract { pages: range }, u64::MAX).unwrap();
    assert_eq!(extracted.pages, 3);
    // Only the three pages are copied, not the other 197.
    assert!(
        extracted.bytes.len() * 20 < many.len(),
        "{} of {} bytes",
        extracted.bytes.len(),
        many.len()
    );
    let path = dir.join("extracted.pdf");
    fs::write(&path, &extracted.bytes).unwrap();
    assert_eq!(page_count(&path, None), Ok(3));

    let rotate = Transform::Rotate {
        rotation: Rotation::Quarter,
        pages: PageRange {
            first: 2,
            last: None,
        },
    };
    let once = transform_bytes(&extracted.bytes, &rotate, u64::MAX).unwrap();
    assert_eq!(once.pages, 3);
    assert_eq!(count(&once.bytes, b"/Rotate 90"), 2, "pages 2 and 3 only");
    // Rotation adds to the page's own: twice is a half turn.
    let twice = transform_bytes(&once.bytes, &rotate, u64::MAX).unwrap();
    assert_eq!(count(&twice.bytes, b"/Rotate 180"), 2);

    let user = format!("user-{:x}", std::process::id() ^ 0x3c3c);
    let owner = format!("owner-{:x}", std::process::id() ^ 0xc3c3);
    let encrypted = transform_bytes(
        &two,
        &Transform::Encrypt {
            user: user.clone(),
            owner: owner.clone(),
        },
        u64::MAX,
    )
    .unwrap();
    assert_eq!(encrypted.pages, 2);
    assert!(count(&encrypted.bytes, b"/AESV3") > 0, "AES-256");
    let path = dir.join("encrypted.pdf");
    fs::write(&path, &encrypted.bytes).unwrap();
    assert_eq!(page_count(&path, None), Err(QpdfError::Failed));
    assert_eq!(page_count(&path, Some(&owner)), Ok(2));

    let wrong = Transform::Decrypt {
        password: format!("not-{user}"),
    };
    assert_eq!(
        transform_bytes(&encrypted.bytes, &wrong, u64::MAX).map(|t| t.pages),
        Err(QpdfError::Failed)
    );
    let decrypted = transform_bytes(
        &encrypted.bytes,
        &Transform::Decrypt {
            password: user.clone(),
        },
        u64::MAX,
    )
    .unwrap();
    assert_eq!(decrypted.pages, 2);
    assert_eq!(count(&decrypted.bytes, b"/Encrypt"), 0);
    assert_eq!(count(&decrypted.bytes, user.as_bytes()), 0);
    assert!(scan(&decrypted.bytes, &ScanLimits::default(), &mut || Ok(())).is_ok());
    fs::remove_dir_all(&dir).unwrap();
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn memory_transforms_fail_with_typed_errors() {
    require_qpdf();
    let one = fs::read(corpus("valid/pdf/one-page.pdf")).unwrap();
    let outside = Transform::Extract {
        pages: PageRange {
            first: 2,
            last: None,
        },
    };
    let result = |input: &[u8], transform: &Transform, limit| {
        transform_bytes(input, transform, limit).map(|t| t.pages)
    };
    assert_eq!(
        result(&one, &outside, u64::MAX),
        Err(QpdfError::OutsideDocument)
    );
    assert_eq!(
        result(&one, &Transform::Rewrite, 64),
        Err(QpdfError::OutputTooLarge)
    );
    let merge = Transform::Merge { others: Vec::new() };
    assert!(matches!(
        result(&one, &merge, u64::MAX),
        Err(QpdfError::InvalidArgument(_))
    ));
    for bad in [&b""[..], b"%PDF-1.7\n", b"MZ not a pdf"] {
        assert_eq!(
            result(bad, &Transform::Rewrite, u64::MAX),
            Err(QpdfError::Failed)
        );
    }
    // A repaired input says so.
    let cut = &one[..one.len() - 40];
    if let Ok(repaired) = transform_bytes(cut, &Transform::Rewrite, u64::MAX) {
        assert_eq!(repaired.outcome, paperwarden_qpdf::Outcome::Repaired);
    }
}

fn bounds() -> JobBounds {
    JobBounds {
        max_input_bytes: 64 << 20,
        max_output_bytes: 64 << 20,
        time_limit: Duration::from_secs(30),
        memory_budget: 512 << 20,
    }
}

fn service_job(
    input: &[u8],
    transform: &Transform,
    bounds: &JobBounds,
) -> (ServiceStatus, Vec<u8>) {
    let spec = transform.encode().unwrap();
    let mut output = Vec::new();
    let deadline = Instant::now() + bounds.time_limit;
    let status = transform_job(input, &mut output, &spec, bounds, deadline);
    (status, output)
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn the_service_job_answers_with_a_status_and_writes_only_a_result() {
    require_qpdf();
    let one = fs::read(corpus("valid/pdf/one-page.pdf")).unwrap();
    let (status, output) = service_job(&one, &Transform::Rewrite, &bounds());
    assert_eq!(status, ServiceStatus::Transformed);
    assert!(output.starts_with(b"%PDF-"));

    let cases = [
        (
            Transform::Extract {
                pages: PageRange {
                    first: 3,
                    last: None,
                },
            },
            bounds(),
            ServiceStatus::OutsideDocument,
        ),
        (
            Transform::Rewrite,
            JobBounds {
                max_output_bytes: 64,
                ..bounds()
            },
            ServiceStatus::OutputTooLarge,
        ),
        (
            Transform::Rewrite,
            JobBounds {
                max_input_bytes: 64,
                ..bounds()
            },
            ServiceStatus::InputTooLarge,
        ),
    ];
    for (transform, bounds, expected) in cases {
        let (status, output) = service_job(&one, &transform, &bounds);
        assert_eq!(status, expected, "{transform:?}");
        assert!(
            output.is_empty(),
            "{transform:?} wrote {} bytes",
            output.len()
        );
    }
    let (status, output) = service_job(b"not a pdf", &Transform::Rewrite, &bounds());
    assert_eq!(status, ServiceStatus::TransformFailed);
    assert!(output.is_empty());

    let mut output = Vec::new();
    let status = transform_job(&one[..], &mut output, b"garbage", &bounds(), Instant::now());
    assert_eq!(status, ServiceStatus::InvalidRequest);
    // Past the deadline nothing is written.
    let spec = Transform::Rewrite.encode().unwrap();
    let status = transform_job(&one[..], &mut output, &spec, &bounds(), Instant::now());
    assert_eq!(status, ServiceStatus::TimedOut);
    assert!(output.is_empty());
}

/// The corpus manifest, read without a JSON dependency: only the fields
/// these tests need, from the generator's fixed layout.
mod serde_like {
    use std::path::Path;

    pub struct Fixture {
        pub path: String,
        pub outcome: String,
    }

    pub struct Manifest(Vec<Fixture>);

    impl Manifest {
        pub fn pdf_fixtures(&self) -> impl Iterator<Item = &Fixture> {
            self.0
                .iter()
                .filter(|fixture| fixture.path.ends_with(".pdf"))
        }
    }

    fn field(entry: &str, name: &str) -> Option<String> {
        let key = format!("\"{name}\": \"");
        let start = entry.find(&key)? + key.len();
        let end = entry[start..].find('"')? + start;
        Some(entry[start..end].to_owned())
    }

    pub fn read(path: &Path) -> Manifest {
        let text = std::fs::read_to_string(path).unwrap();
        let fixtures = text
            .split("\"path\": ")
            .skip(1)
            .filter_map(|entry| {
                let entry = format!("\"path\": {entry}");
                Some(Fixture {
                    path: field(&entry, "path")?,
                    outcome: field(&entry, "outcome")?,
                })
            })
            .collect();
        Manifest(fixtures)
    }
}

/// A photo-like image: smooth gradients with fine texture, which Flate
/// stores poorly and JPEG well.
fn photo(width: u32, height: u32, components: u32) -> Vec<u8> {
    let mut out = Vec::with_capacity((width * height * components) as usize);
    for y in 0..height {
        for x in 0..width {
            let grain = ((x.wrapping_mul(7919) ^ y.wrapping_mul(104_729)) % 23) as u8;
            for c in 0..components {
                let base = (x * 200 / width + y * 55 / height + c * 40) as u8;
                out.push(base.wrapping_add(grain));
            }
        }
    }
    out
}

/// A one-page US Letter PDF holding every kind of image Compress has to
/// tell apart, each drawn on the page:
/// - Im1: a 2400 x 1600 RGB photo, Flate, with a Flate soft mask (a
///   smooth fade, obj 7);
/// - Im2: a 1800 x 1800 grey JPEG at quality 95;
/// - Fm1: a form holding Im3, a 1000 x 1000 RGB photo stored raw;
/// - Im4: a 500 x 500 CMYK image, Flate;
/// - Im5: a 2000 x 2000 stencil mask, 1 bit, Flate.
fn image_pdf() -> Vec<u8> {
    use miniz_oxide::deflate::compress_to_vec_zlib;
    let flate = |data: &[u8]| compress_to_vec_zlib(data, 6);
    let mut grey_jpeg = Vec::new();
    jpeg_encoder::Encoder::new(&mut grey_jpeg, 95)
        .encode(
            &photo(1800, 1800, 1),
            1800,
            1800,
            jpeg_encoder::ColorType::Luma,
        )
        .unwrap();
    let stencil: Vec<u8> = (0..2000 * 250)
        .map(|i| if i % 3 == 0 { 0xF0 } else { 0x0F })
        .collect();
    let content = b"q 300 0 0 200 50 550 cm /Im1 Do Q q 200 0 0 200 350 550 cm /Im2 Do Q \
q 150 0 0 150 50 350 cm /Fm1 Do Q q 100 0 0 100 250 350 cm /Im4 Do Q \
q 100 0 0 100 400 350 cm /Im5 Do Q";
    let stream = |dict: String, data: Vec<u8>| -> Vec<u8> {
        let mut out = format!("<< {dict} /Length {} >>\nstream\n", data.len()).into_bytes();
        out.extend_from_slice(&data);
        out.extend_from_slice(b"\nendstream");
        out
    };
    let objects: Vec<Vec<u8>> = vec![
        b"<< /Type /Catalog /Pages 2 0 R >>".to_vec(),
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>".to_vec(),
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 10 0 R \
/Resources << /XObject << /Im1 4 0 R /Im2 5 0 R /Fm1 6 0 R /Im4 8 0 R /Im5 9 0 R >> >> >>"
            .to_vec(),
        stream(
            "/Type /XObject /Subtype /Image /Width 2400 /Height 1600 /ColorSpace /DeviceRGB \
/BitsPerComponent 8 /Filter /FlateDecode /SMask 7 0 R"
                .into(),
            flate(&photo(2400, 1600, 3)),
        ),
        stream(
            "/Type /XObject /Subtype /Image /Width 1800 /Height 1800 /ColorSpace /DeviceGray \
/BitsPerComponent 8 /Filter /DCTDecode"
                .into(),
            grey_jpeg,
        ),
        stream(
            "/Type /XObject /Subtype /Form /BBox [0 0 1 1] /Resources << /XObject << /Im3 11 0 R >> >>"
                .into(),
            b"q 1 0 0 1 0 0 cm /Im3 Do Q".to_vec(),
        ),
        stream(
            "/Type /XObject /Subtype /Image /Width 2400 /Height 1600 /ColorSpace /DeviceGray \
/BitsPerComponent 8 /Filter /FlateDecode"
                .into(),
            // A smooth fade, as soft masks are.
            flate(&(0..2400 * 1600).map(|i| ((i % 2400) * 255 / 2400) as u8).collect::<Vec<_>>()),
        ),
        stream(
            "/Type /XObject /Subtype /Image /Width 500 /Height 500 /ColorSpace /DeviceCMYK \
/BitsPerComponent 8 /Filter /FlateDecode"
                .into(),
            flate(&photo(500, 500, 4)),
        ),
        stream(
            "/Type /XObject /Subtype /Image /Width 2000 /Height 2000 /ImageMask true \
/BitsPerComponent 1 /Filter /FlateDecode"
                .into(),
            flate(&stencil),
        ),
        stream(String::new(), content.to_vec()),
        stream(
            "/Type /XObject /Subtype /Image /Width 1000 /Height 1000 /ColorSpace /DeviceRGB \
/BitsPerComponent 8"
                .into(),
            photo(1000, 1000, 3),
        ),
    ];
    let mut pdf = b"%PDF-1.7\n".to_vec();
    let mut offsets = Vec::new();
    for (index, object) in objects.iter().enumerate() {
        offsets.push(pdf.len());
        pdf.extend_from_slice(format!("{} 0 obj\n", index + 1).as_bytes());
        pdf.extend_from_slice(object);
        pdf.extend_from_slice(b"\nendobj\n");
    }
    let xref = pdf.len();
    pdf.extend_from_slice(
        format!("xref\n0 {}\n0000000000 65535 f \n", objects.len() + 1).as_bytes(),
    );
    for offset in offsets {
        pdf.extend_from_slice(format!("{offset:010} 00000 n \n").as_bytes());
    }
    pdf.extend_from_slice(
        format!(
            "trailer\n<< /Size {} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n",
            objects.len() + 1
        )
        .as_bytes(),
    );
    pdf
}

/// What an image dictionary in `pdf` says: its width, height and filter,
/// by its own object number. Image dictionaries are never inside object
/// streams (streams cannot be), so they can be read as text.
fn image_dicts(pdf: &[u8]) -> Vec<(u32, u32, u32, String)> {
    let text = String::from_utf8_lossy(pdf);
    let number = |dict: &str, key: &str| -> Option<u32> {
        let rest = dict.split(key).nth(1)?;
        rest.trim_start()
            .split(|c: char| !c.is_ascii_digit())
            .next()?
            .parse()
            .ok()
    };
    let mut out = Vec::new();
    for chunk in text.split("endobj") {
        let Some(header) = chunk.find(" obj") else {
            continue;
        };
        let dict = chunk[header..].split("stream").next().unwrap_or("");
        if !dict.contains("/Subtype /Image") {
            continue;
        }
        let id = chunk[..header]
            .split_whitespace()
            .next()
            .unwrap()
            .parse()
            .unwrap();
        let filter = dict
            .split("/Filter")
            .nth(1)
            .and_then(|rest| rest.split_whitespace().next())
            .unwrap_or("none")
            .to_owned();
        out.push((
            id,
            number(dict, "/Width").unwrap(),
            number(dict, "/Height").unwrap(),
            filter,
        ));
    }
    out.sort();
    out
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn compressing_shrinks_photos_and_leaves_everything_else() {
    require_qpdf();
    let input = image_pdf();
    let before = image_dicts(&input);
    assert_eq!(before.len(), 6, "{before:?}");
    let balanced = Transform::Compress {
        level: CompressLevel::Balanced,
    };
    let out = transform_bytes(&input, &balanced, u64::MAX).unwrap();
    assert_eq!(out.pages, 1);
    let after = image_dicts(&out.bytes);
    println!(
        "{{\"in_kb\":{},\"out_kb\":{},\"images\":{after:?}}}",
        input.len() >> 10,
        out.bytes.len() >> 10
    );
    // Letter is 11 inches long: at 150 pixels per inch, 1650 pixels at most.
    let by_size = |w: u32, h: u32| after.iter().find(|i| (i.1, i.2) == (w, h)).cloned();
    let photo = by_size(1650, 1100).expect("the RGB photo, shrunk");
    assert_eq!(photo.3, "/DCTDecode");
    let grey = by_size(1650, 1650).expect("the grey JPEG, shrunk");
    assert_eq!(grey.3, "/DCTDecode");
    let inner = by_size(1000, 1000).expect("the photo inside the form, kept at its size");
    assert_eq!(inner.3, "/DCTDecode");
    // The soft mask, the CMYK image and the stencil mask are untouched.
    assert!(after
        .iter()
        .any(|i| (i.1, i.2, i.3.as_str()) == (2400, 1600, "/FlateDecode")));
    assert!(after
        .iter()
        .any(|i| (i.1, i.2, i.3.as_str()) == (500, 500, "/FlateDecode")));
    assert!(after
        .iter()
        .any(|i| (i.1, i.2, i.3.as_str()) == (2000, 2000, "/FlateDecode")));
    assert_eq!(after.len(), 6);
    assert!(
        out.bytes.len() < input.len() / 3,
        "{} of {}",
        out.bytes.len(),
        input.len()
    );

    // The result passes PaperWarden's own pre-check, like any input.
    scan(&out.bytes, &ScanLimits::default(), &mut || Ok(())).unwrap();

    // Smallest goes further, to 100 pixels per inch: 1100 pixels.
    let smallest = Transform::Compress {
        level: CompressLevel::Smallest,
    };
    let small = transform_bytes(&input, &smallest, u64::MAX).unwrap();
    assert!(image_dicts(&small.bytes)
        .iter()
        .any(|i| (i.1, i.2) == (1100, 733)));
    assert!(small.bytes.len() < out.bytes.len());

    // Compressing again finds nothing more worth a generation of loss.
    let again = transform_bytes(&out.bytes, &balanced, u64::MAX).unwrap();
    assert_eq!(image_dicts(&again.bytes), after);
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn compressing_a_text_pdf_keeps_its_pages_and_runs_as_a_job() {
    require_qpdf();
    let dir = scratch("compress");
    let compress = Transform::Compress {
        level: CompressLevel::Balanced,
    };
    for name in [
        "valid/pdf/many-pages-200.pdf",
        "valid/pdf/two-pages-flate.pdf",
    ] {
        let input = fs::read(corpus(name)).unwrap();
        let out = transform_bytes(&input, &compress, u64::MAX).unwrap();
        assert_eq!(
            Some(out.pages),
            page_count(&corpus(name), None).ok(),
            "{name}"
        );
        println!(
            "{{\"fixture\":{name:?},\"in\":{},\"out\":{}}}",
            input.len(),
            out.bytes.len()
        );
    }
    // Through the job runner, with the pre-check before and after.
    let pdf = dir.join("photos.pdf");
    fs::write(&pdf, image_pdf()).unwrap();
    let destination = dir.join("out.pdf");
    run_job(&pdf, compress, &dir.join("jobs"), &destination).unwrap();
    assert!(fs::metadata(&destination).unwrap().len() < fs::metadata(&pdf).unwrap().len() / 3);
    let _ = fs::remove_dir_all(&dir);
}

fn precheck(bytes: &[u8]) -> Report {
    scan(bytes, &ScanLimits::default(), &mut || Ok(())).expect("the pre-check allows it")
}

/// Every stream's data, inflated where it is Flate, joined: qpdf compresses
/// streams it writes, so their text cannot be searched for directly.
fn stream_text(pdf: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    let mut at = 0;
    while let Some(start) = pdf[at..].windows(6).position(|w| w == b"stream") {
        let mut data = at + start + 6;
        if pdf.get(data) == Some(&b'\r') {
            data += 1;
        }
        if pdf.get(data) == Some(&b'\n') {
            data += 1;
        }
        let Some(end) = pdf[data..].windows(9).position(|w| w == b"endstream") else {
            break;
        };
        let raw = &pdf[data..data + end];
        match miniz_oxide::inflate::decompress_to_vec_zlib(raw) {
            Ok(text) => out.extend_from_slice(&text),
            Err(_) => out.extend_from_slice(raw),
        }
        out.push(b'\n');
        at = data + end + 9;
    }
    out
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn cleaning_removes_every_kind_chosen_and_keeps_the_newest_page() {
    require_qpdf();
    let name = "security/pdf/hidden-data.pdf";
    let input = fs::read(corpus(name)).unwrap();
    let before = precheck(&input);
    assert_eq!(before.earlier_versions, 1);
    assert_eq!(before.hidden.len(), 6, "{:?}", before.hidden);

    let all = Transform::Sanitize { clean: Clean::ALL };
    let clean = transform_bytes(&input, &all, u64::MAX).unwrap();
    assert_eq!(clean.pages, 1);
    let after = precheck(&clean.bytes);
    assert_eq!(after.active_content, []);
    assert_eq!(after.hidden, []);
    assert_eq!(after.properties, []);
    for gone in [
        &b"Example Author"[..],
        b"Example Editor",
        b"tracked-link",
        b"Review note",
        b"note.txt",
        b"inert application data",
    ] {
        assert_eq!(
            count(&clean.bytes, gone),
            0,
            "{}",
            String::from_utf8_lossy(gone)
        );
    }
    let text = stream_text(&clean.bytes);
    assert_eq!(count(&text, b"(PaperWarden corpus, revised) Tj"), 1);
    assert_eq!(
        count(&text, b"(PaperWarden corpus) Tj"),
        0,
        "the earlier version"
    );
    for gone in [&b"xmpmeta"[..], b"inert attachment", b"inert corpus marker"] {
        assert_eq!(count(&text, gone), 0, "{}", String::from_utf8_lossy(gone));
    }
    // The same input always gives the same result, with an ID of its own.
    let again = transform_bytes(&input, &all, u64::MAX).unwrap();
    assert_eq!(again.bytes, clean.bytes);
    assert_eq!(count(&clean.bytes, b"/ID ["), 1);

    // Through the job runner, with the pre-check before and after.
    let dir = scratch("sanitize");
    let destination = dir.join("out.pdf");
    run_job(&corpus(name), all, &dir.join("jobs"), &destination).unwrap();
    assert_eq!(fs::read(&destination).unwrap(), clean.bytes);
    no_workspace(&dir.join("jobs"));
    let _ = fs::remove_dir_all(&dir);
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn cleaning_removes_only_what_is_chosen() {
    require_qpdf();
    let input = fs::read(corpus("security/pdf/hidden-data.pdf")).unwrap();
    let only = |clean: Clean| {
        let out = transform_bytes(&input, &Transform::Sanitize { clean }, u64::MAX).unwrap();
        precheck(&out.bytes)
    };

    // Nothing chosen: only the earlier version goes, as in any rewrite.
    let nothing = only(Clean::default());
    assert_eq!(nothing.earlier_versions, 0);
    assert_eq!(
        nothing.hidden,
        [
            HiddenData::Properties,
            HiddenData::XmpMetadata,
            HiddenData::Comments,
            HiddenData::Thumbnails,
            HiddenData::ApplicationData,
        ]
    );
    assert_eq!(
        nothing.active_content,
        [
            ActiveContent::JavaScript,
            ActiveContent::Uri,
            ActiveContent::EmbeddedFile
        ]
    );

    let metadata = only(Clean {
        metadata: true,
        ..Clean::default()
    });
    assert_eq!(metadata.hidden, [HiddenData::Comments]);
    assert_eq!(metadata.active_content.len(), 3);

    let comments = only(Clean {
        comments: true,
        ..Clean::default()
    });
    assert!(!comments.hidden.contains(&HiddenData::Comments));
    assert!(comments.hidden.contains(&HiddenData::Properties));

    // Everything but the links.
    let links_kept = only(Clean {
        links: false,
        ..Clean::ALL
    });
    assert_eq!(links_kept.active_content, [ActiveContent::Uri]);
    assert_eq!(links_kept.hidden, []);

    let attachments = only(Clean {
        attachments: true,
        ..Clean::default()
    });
    assert_eq!(
        attachments.active_content,
        [ActiveContent::JavaScript, ActiveContent::Uri]
    );
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn cleaning_removes_active_content_even_from_an_encrypted_pdf() {
    require_qpdf();
    let all = Transform::Sanitize { clean: Clean::ALL };
    for name in [
        "security/pdf/javascript-openaction.pdf",
        "security/pdf/launch-and-uri-actions.pdf",
        "security/pdf/encrypted-javascript.pdf",
        "valid/pdf/two-pages-flate.pdf",
    ] {
        let input = fs::read(corpus(name)).unwrap();
        let out = transform_bytes(&input, &all, u64::MAX).unwrap();
        assert_eq!(
            Some(out.pages),
            page_count(&corpus(name), None).ok(),
            "{name}"
        );
        let after = precheck(&out.bytes);
        assert_eq!(after.active_content, [], "{name}");
        assert_eq!(after.hidden, [], "{name}");
    }
    // An encrypted document stays encrypted.
    let encrypted = fs::read(corpus("security/pdf/encrypted-javascript.pdf")).unwrap();
    let out = transform_bytes(&encrypted, &all, u64::MAX).unwrap();
    assert_eq!(count(&out.bytes, b"/Encrypt"), 1);
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn arranging_reorders_repeats_and_leaves_out_pages() {
    require_qpdf();
    let many = fs::read(corpus("valid/pdf/many-pages-200.pdf")).unwrap();
    let arrange = |order: Vec<u32>| transform_bytes(&many, &Transform::Arrange { order }, u64::MAX);

    let result = arrange(vec![5, 2, 2, 9]).unwrap();
    assert_eq!(result.pages, 4);
    let text = String::from_utf8_lossy(&stream_text(&result.bytes)).into_owned();
    let at = |page: u32, from: usize| {
        text[from..]
            .find(&format!("(Page {page}) Tj"))
            .map(|found| found + from)
    };
    // qpdf writes content in page order. A repeated page is a page of its
    // own that shares the first one's content, so that text appears once.
    let first = at(5, 0).expect("page 5");
    let second = at(2, first).expect("page 2");
    let third = at(9, second).expect("page 9");
    assert!(first < second && second < third);
    assert_eq!(text.matches("(Page 2) Tj").count(), 1);
    // Everything else was left out, not hidden.
    for page in [1, 3, 4, 6, 200] {
        assert_eq!(at(page, 0), None, "page {page} reached the result");
    }
    // The result is a document of its own, with every page counted.
    assert_eq!(
        count(&result.bytes, b"/Type /Page\n") + count(&result.bytes, b"/Type /Page "),
        4
    );

    // A single page, and the whole document in reverse.
    assert_eq!(arrange(vec![200]).unwrap().pages, 1);
    let reversed = arrange((1..=200).rev().collect()).unwrap();
    assert_eq!(reversed.pages, 200);

    // Typed errors, before or without a result.
    assert!(matches!(
        arrange(vec![]),
        Err(QpdfError::InvalidArgument(_))
    ));
    assert!(matches!(
        arrange(vec![0]),
        Err(QpdfError::InvalidArgument(_))
    ));
    assert!(matches!(
        arrange(vec![1; paperwarden_qpdf::MAX_ARRANGE_PAGES + 1]),
        Err(QpdfError::InvalidArgument(_))
    ));
    assert!(matches!(
        arrange(vec![1, 201]),
        Err(QpdfError::OutsideDocument)
    ));
}

/// A PDF of `objects` (the first is the catalog), with a correct
/// cross-reference table.
fn pdf_of(objects: &[&str]) -> Vec<u8> {
    pdf_with(objects, "")
}

/// A PDF of `objects`, numbered from 1 (the catalog), with `trailer` added
/// to its trailer.
fn pdf_with(objects: &[&str], trailer: &str) -> Vec<u8> {
    let mut out = b"%PDF-1.7\n".to_vec();
    let mut offsets = Vec::new();
    for (index, body) in objects.iter().enumerate() {
        offsets.push(out.len());
        out.extend_from_slice(format!("{} 0 obj\n{body}\nendobj\n", index + 1).as_bytes());
    }
    let xref = out.len();
    out.extend_from_slice(
        format!("xref\n0 {}\n0000000000 65535 f \n", objects.len() + 1).as_bytes(),
    );
    for offset in offsets {
        out.extend_from_slice(format!("{offset:010} 00000 n \n").as_bytes());
    }
    out.extend_from_slice(
        format!(
            "trailer\n<< /Size {} /Root 1 0 R {trailer} >>\nstartxref\n{xref}\n%%EOF\n",
            objects.len() + 1
        )
        .as_bytes(),
    );
    out
}

fn signature_on(page: u32, place: Placement) -> Transform {
    Transform::Sign {
        signature: Signature {
            page,
            place,
            ink: Ink::Blue,
            strokes: vec![vec![(0, 0), (65_535, 65_535)], vec![(32_768, 32_768)]],
        },
    }
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn a_signature_is_drawn_on_its_page_over_the_content_kept_as_it_was() {
    require_qpdf();
    let two = fs::read(corpus("valid/pdf/two-pages-flate.pdf")).unwrap();
    let corner = Placement {
        x: 0,
        y: 0,
        width: 65_535,
        height: 65_535,
    };
    let signed = transform_bytes(&two, &signature_on(2, corner), u64::MAX).unwrap();
    assert_eq!(signed.pages, 2);
    let text = String::from_utf8_lossy(&stream_text(&signed.bytes)).into_owned();
    // Both pages' own text is still there, and the signature once, in blue,
    // after the page's content in its own graphics state.
    assert!(
        text.contains("Page one") && text.contains("Page two"),
        "{text}"
    );
    assert_eq!(text.matches("0.05 0.15 0.55 RG").count(), 1, "{text}");
    let (open, page_two, close) = (
        text.find("q\n").expect("the content is wrapped"),
        text.find("Page two").unwrap(),
        text.find("\nQ\nq\n0.05").expect("then restored"),
    );
    assert!(open < page_two && page_two < close, "{text}");
    // Nothing active or hidden came in with it.
    let report = precheck(&signed.bytes);
    assert_eq!(report.active_content, []);
    assert_eq!(report.earlier_versions, 0);

    // A page with no content of its own, turned a quarter turn by its
    // parent, cropped: the signature's first point is the shown top-left
    // corner, which is the crop box's bottom-left.
    let turned = pdf_of(&[
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 /Rotate 90 /MediaBox [0 0 600 800] >>",
        "<< /Type /Page /Parent 2 0 R /CropBox [50 100 550 700] /Resources << >> >>",
    ]);
    let signed = transform_bytes(&turned, &signature_on(1, corner), u64::MAX).unwrap();
    let text = String::from_utf8_lossy(&stream_text(&signed.bytes)).into_owned();
    assert!(text.contains("50.00 100.00 m 550.00 700.00 l S"), "{text}");
    // Nothing to wrap: the only graphics state saved is the signature's.
    assert_eq!(text.matches("q\n").count(), 1, "{text}");

    // Errors, typed, with no result.
    assert!(matches!(
        transform_bytes(&two, &signature_on(3, corner), u64::MAX),
        Err(QpdfError::OutsideDocument)
    ));
    let off = Placement { x: 1, ..corner };
    assert!(matches!(
        transform_bytes(&two, &signature_on(1, off), u64::MAX),
        Err(QpdfError::InvalidArgument(_))
    ));
    let encrypted = fs::read(corpus("security/pdf/encrypted-javascript.pdf")).unwrap();
    // An encrypted PDF that opens without a password is signed, and stays
    // encrypted.
    let signed = transform_bytes(&encrypted, &signature_on(1, corner), u64::MAX).unwrap();
    assert!(count(&signed.bytes, b"/Encrypt") > 0);
}

/// A stream object holding `data`, unfiltered.
fn stream(data: &str) -> String {
    format!("<< /Length {} >>\nstream\n{data}\nendstream", data.len())
}

/// `pdf`, followed by every Flate stream in it inflated: what a reader could
/// get out of the file.
fn readable(pdf: &[u8]) -> Vec<u8> {
    let mut out = pdf.to_vec();
    let mut rest = pdf;
    while let Some(start) = rest.windows(6).position(|w| w == b"stream") {
        let body = &rest[start + 6..];
        let body = body
            .strip_prefix(b"\r\n")
            .or_else(|| body.strip_prefix(b"\n"))
            .unwrap_or(body);
        let Some(end) = body.windows(9).position(|w| w == b"endstream") else {
            break;
        };
        if let Ok(inflated) = miniz_oxide::inflate::decompress_to_vec_zlib(&body[..end]) {
            out.extend_from_slice(&inflated);
        }
        rest = &body[end + 9..];
    }
    out
}

/// Draws every page of a three-page document as blank Letter, as PDFium
/// would draw a page, and finds `text` on every page of what it opens.
struct Blank {
    text: &'static str,
}

impl Pages for Blank {
    fn count(&self) -> u32 {
        3
    }

    fn size(&mut self, _: u32) -> Option<(f64, f64)> {
        Some((612.0, 792.0))
    }

    fn draw(&mut self, _: u32, max_side: u32) -> Option<Drawing> {
        let (width, height) = (max_side * 612 / 792, max_side);
        Some(Drawing {
            width_pt: 0.0,
            height_pt: 0.0,
            width,
            height,
            rgba: vec![255; (width * height * 4) as usize],
        })
    }

    fn text(&mut self, _: u32) -> Option<String> {
        Some(self.text.to_owned())
    }
}

/// A three-page document whose second page says "Secret" everywhere it
/// can: its text, a comment, a form field's value and widget, its thumbnail
/// and application data, the structure tree, an XFA form and the
/// properties. The other pages, and a field on page 3, say "Public".
fn secrets() -> Vec<u8> {
    let font = "/Font << /F1 11 0 R >>";
    let text = |words: &str| stream(&format!("BT /F1 12 Tf 72 700 Td ({words}) Tj ET"));
    pdf_with(
        &[
            "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [8 0 R 9 0 R] /XFA 12 0 R >> \
             /StructTreeRoot 10 0 R /MarkInfo << /Marked true >> >>",
            &format!(
                "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 /Rotate 0 \
                 /MediaBox [0 0 612 792] /Resources << {font} >> >>"
            ),
            "<< /Type /Page /Parent 2 0 R /Contents 6 0 R >>",
            "<< /Type /Page /Parent 2 0 R /Contents 7 0 R /Annots [13 0 R 8 0 R] /Thumb 14 0 R \
             /PieceInfo << /App << /Private (Secret piece) >> >> /StructParents 0 >>",
            "<< /Type /Page /Parent 2 0 R /Contents 15 0 R /Annots [9 0 R] >>",
            &text("Public one"),
            &text("Secret 4111"),
            "<< /Type /Annot /Subtype /Widget /FT /Tx /T (name) /V (Secret value) \
             /Rect [72 600 300 620] /P 4 0 R >>",
            "<< /Type /Annot /Subtype /Widget /FT /Tx /T (other) /V (Public value) \
             /Rect [72 600 300 620] /P 5 0 R >>",
            "<< /Type /StructTreeRoot /K << /S /P /ActualText (Secret alt) /Pg 4 0 R /K 0 >> >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            &stream("<xdp>Secret xfa</xdp>"),
            "<< /Type /Annot /Subtype /Text /Rect [0 0 10 10] /Contents (Secret note) >>",
            &stream("Secret thumb"),
            &text("Public three"),
            "<< /Title (Secret title) /Author (Someone) >>",
        ],
        "/Info 16 0 R",
    )
}

fn redaction(page: u32) -> Transform {
    Transform::Redact {
        marks: vec![Redaction {
            page,
            area: Placement {
                x: 0,
                y: 0,
                width: 30_000,
                height: 10_000,
            },
        }],
    }
}

fn blank(
    text: &'static str,
) -> impl for<'b> Fn(&'b [u8]) -> Result<Box<dyn Pages + 'b>, ServiceStatus> {
    move |_| Ok(Box::new(Blank { text }))
}

fn redact_job(input: &[u8], transform: &Transform, text: &'static str) -> (ServiceStatus, Vec<u8>) {
    let spec = transform.encode().unwrap();
    let mut output = Vec::new();
    let open = blank(text);
    let status = transform_job_drawing(
        input,
        &mut output,
        &spec,
        &bounds(),
        Instant::now() + Duration::from_secs(60),
        &open,
    );
    (status, output)
}

fn page_count_of(pdf: &[u8]) -> u32 {
    transform_bytes(pdf, &Transform::Rewrite, 64 << 20)
        .unwrap()
        .pages
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn a_redacted_page_keeps_nothing_of_what_it_had() {
    require_qpdf();
    let input = secrets();
    assert_eq!(count(&readable(&input), b"Secret"), 8);
    let (status, output) = redact_job(&input, &redaction(2), "");
    assert_eq!(status, ServiceStatus::Transformed);

    // Nothing that said "Secret" is left anywhere, compressed or not, or
    // written in hex, and what the other pages had is.
    let everything = readable(&output);
    assert_eq!(count(&everything, b"Secret"), 0);
    let hex: String = b"Secret".iter().map(|b| format!("{b:02x}")).collect();
    assert_eq!(count(&everything.to_ascii_lowercase(), hex.as_bytes()), 0);
    for kept in [&b"Public one"[..], b"Public three", b"Public value"] {
        assert_eq!(
            count(&everything, kept),
            1,
            "{}",
            String::from_utf8_lossy(kept)
        );
    }
    // The page is one picture, drawn at 200 pixels per inch.
    assert_eq!(count(&output, b"/DCTDecode"), 1);
    assert_eq!(count(&output, b"/Width 1700"), 1);
    for gone in [&b"/StructTreeRoot"[..], b"/XFA", b"/Thumb", b"/Title"] {
        assert_eq!(count(&output, gone), 0, "{}", String::from_utf8_lossy(gone));
    }
    // The other field and its widget are still there.
    assert_eq!(count(&output, b"/T (other)"), 1);
    let report = scan(&output, &ScanLimits::default(), &mut || Ok(())).unwrap();
    assert_eq!(report.earlier_versions, 0);
    assert!(report.active_content.is_empty());
    assert_eq!(page_count_of(&output), 3);
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn a_redaction_is_written_only_once_no_text_is_left() {
    require_qpdf();
    let input = secrets();
    // PDFium still finds text on the redacted page: nothing is written.
    let (status, output) = redact_job(&input, &redaction(2), "left over");
    assert_eq!(status, ServiceStatus::NotVerified);
    assert!(output.is_empty());
    // A page past the end.
    let (status, output) = redact_job(&input, &redaction(4), "");
    assert_eq!(status, ServiceStatus::OutsideDocument);
    assert!(output.is_empty());
    // Without PDFium, or outside the service, redaction is refused.
    let (status, output) = service_job(&input, &redaction(2), &bounds());
    assert_eq!(status, ServiceStatus::LibraryUnavailable);
    assert!(output.is_empty());
    assert!(matches!(
        transform_bytes(&input, &redaction(2), 64 << 20),
        Err(QpdfError::InvalidArgument(_))
    ));
}

/// A one-page form: a name, a comment box, a check box, a colour to pick
/// with radio buttons, a country list, a serial number in cells, and what
/// must not be offered: a button, a password, a read-only field, a signature
/// and a field on no page. The names and a value sit on parent fields.
fn form_pdf() -> Vec<u8> {
    let state = |name: &str| format!("/AP << /N << /{name} 14 0 R /Off 14 0 R >> >> /AS /Off");
    let widget = "/Type /Annot /Subtype /Widget";
    pdf_of(&[
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /DA (/Helv 0 Tf 0 0 1 rg) /XFA 14 0 R \
         /Fields [4 0 R 6 0 R 7 0 R 8 0 R 11 0 R 12 0 R 13 0 R 15 0 R 16 0 R 17 0 R 18 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Annots [5 0 R 6 0 R 7 0 R 9 0 R \
         10 0 R 11 0 R 12 0 R 13 0 R 15 0 R 16 0 R 17 0 R] >>",
        "<< /T (person) /FT /Tx /V (Old) /Kids [5 0 R] >>",
        &format!("<< {widget} /T (name) /TU (Full  name) /Ff 2 /Rect [72 700 272 720] /Parent 4 0 R /RV (<b>) >>"),
        &format!("<< {widget} /FT /Tx /T (notes) /Ff 4096 /Rect [72 600 272 680] /DA (/F 9 Tf 0 g) /MK << /BG [1 1 0] /BC [0] >> >>"),
        &format!("<< {widget} /FT /Btn /T (agree) /Rect [72 580 82 590] {} >>", state("Yes")),
        "<< /FT /Btn /Ff 32768 /T (colour) /Kids [9 0 R 10 0 R] /Opt [(Red one) (Blue one)] >>",
        &format!("<< {widget} /Parent 8 0 R /Rect [72 560 82 570] {} >>", state("0")),
        &format!("<< {widget} /Parent 8 0 R /Rect [92 560 102 570] {} >>", state("1")),
        &format!("<< {widget} /FT /Ch /Ff 131072 /T (country) /Opt [[(PL) (Poland)] [(HU) (Hungary)]] /V (PL) /Rect [72 540 172 555] >>"),
        &format!("<< {widget} /FT /Tx /Ff 16777216 /MaxLen 4 /T (serial) /Rect [72 520 172 535] /MK << /R 90 >> >>"),
        &format!("<< {widget} /FT /Btn /Ff 65536 /T (print) /Rect [0 0 9 9] >>"),
        &stream("<xdp>Old</xdp>"),
        &format!("<< {widget} /FT /Tx /Ff 8192 /T (secret) /Rect [0 0 9 9] >>"),
        &format!("<< {widget} /FT /Tx /Ff 1 /T (fixed) /Rect [0 0 9 9] >>"),
        &format!("<< {widget} /FT /Sig /T (sign) /Rect [0 0 9 9] >>"),
        &format!("<< {widget} /FT /Tx /T (nowhere) /Rect [0 0 9 9] >>"),
    ])
}

fn read_form(pdf: &[u8]) -> Vec<Field> {
    let list = transform_bytes(pdf, &Transform::ReadForm, 1 << 20).unwrap();
    split_form(&list.bytes).unwrap()
}

fn fill_form(pdf: &[u8], values: &[(&str, &str)]) -> Result<Transformed, QpdfError> {
    let fields = read_form(pdf);
    let answers = values
        .iter()
        .map(|(label, value)| Answer {
            field: fields
                .iter()
                .find(|field| field.label == *label)
                .unwrap()
                .id,
            value: (*value).to_owned(),
        })
        .collect();
    let transform = Transform::FillForm { answers };
    // As the service gets it.
    let sent = Transform::decode(&transform.encode().unwrap()).unwrap();
    assert_eq!(sent, transform);
    transform_bytes(pdf, &sent, 1 << 20)
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn a_form_lists_what_a_user_can_fill_in() {
    let fields = read_form(&form_pdf());
    let listed: Vec<_> = fields
        .iter()
        .map(|field| (field.label.as_str(), field.kind, field.value.as_str()))
        .collect();
    let text = |multiline, max_chars| FieldKind::Text {
        multiline,
        max_chars,
    };
    assert_eq!(
        listed,
        [
            ("Full name", text(false, 0), "Old"),
            ("notes", text(true, 0), ""),
            ("agree", FieldKind::Check, ""),
            ("colour", FieldKind::Choice { editable: false }, ""),
            ("country", FieldKind::Choice { editable: false }, "Poland"),
            ("serial", text(false, 4), ""),
        ]
    );
    assert!(fields[0].required && !fields[1].required);
    assert_eq!(fields[3].options, ["Red one", "Blue one"]);
    assert_eq!(fields[4].options, ["Poland", "Hungary"]);
    // A PDF without a form has none.
    assert_eq!(
        read_form(&pdf_of(&[
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 9 9] >>"
        ])),
        []
    );
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn a_form_is_filled_in_and_drawn() {
    let values = [
        ("Full name", "Zoë Šimi"),
        ("notes", "one\ntwo"),
        ("agree", "1"),
        ("colour", "Blue one"),
        ("country", "Hungary"),
        ("serial", "A1"),
    ];
    let filled = fill_form(&form_pdf(), &values).unwrap().bytes;
    let again = read_form(&filled);
    for (label, value) in values {
        let field = again.iter().find(|field| field.label == label).unwrap();
        assert_eq!(field.value, value);
    }
    let raw = String::from_utf8_lossy(&filled);
    assert!(
        raw.contains("/V (HU)"),
        "the stored value, not the shown one"
    );
    assert!(raw.contains("/AS /Yes") && raw.contains("/AS /1"));
    assert!(!raw.contains("/RV") && !raw.contains("/XFA"));
    let drawn = String::from_utf8_lossy(&stream_text(&filled)).into_owned();
    assert!(drawn.contains("<5A6FEB208A696D69"), "not drawn: {drawn}");
    assert!(drawn.contains("<6F6E65> Tj") && drawn.contains("<74776F> Tj"));
    assert!(drawn.contains("1.000 1.000 0.000 rg 0 0 200.00 80.00 re f"));
    assert!(drawn.contains("<41> Tj") && drawn.contains("<31> Tj"));

    // Emptied again: nothing is left of the old values.
    let emptied = values.map(|(label, _)| (label, ""));
    let empty = fill_form(&filled, &emptied).unwrap().bytes;
    assert!(read_form(&empty).iter().all(|field| field.value.is_empty()));
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn a_typed_choice_is_kept_as_it_was_typed() {
    // The country list, now with room to type.
    let form = String::from_utf8(form_pdf()).unwrap();
    let pdf = form.replace("/Ff 131072 /T (country)", "/Ff 393216 /T (country)");
    assert_ne!(pdf, form);
    let country = |pdf: &[u8]| {
        let fields = read_form(pdf);
        let field = fields.iter().find(|field| field.label == "country");
        field.unwrap().value.clone()
    };
    let editable = FieldKind::Choice { editable: true };
    assert!(read_form(pdf.as_bytes())
        .iter()
        .any(|field| field.label == "country" && field.kind == editable));
    let long = "x ".repeat(2000);
    for typed in [
        "Norway",
        "Norway ",
        " Norway",
        "New  York",
        "Norway\u{a0}",
        " ",
        &long,
    ] {
        let filled = fill_form(pdf.as_bytes(), &[("country", typed), ("notes", "kept")])
            .unwrap_or_else(|error| panic!("{typed:?}: {error:?}"))
            .bytes;
        assert_eq!(country(&filled), typed);
    }
    // One the list has, by what it shows and by what it stores.
    for typed in ["Hungary", "HU"] {
        let filled = fill_form(pdf.as_bytes(), &[("country", typed)])
            .unwrap_or_else(|error| panic!("{typed:?}: {error:?}"))
            .bytes;
        assert_eq!(country(&filled), "Hungary");
    }
    assert_eq!(
        fill_form(pdf.as_bytes(), &[("country", "two\nlines")]).unwrap_err(),
        QpdfError::Failed
    );
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn answers_a_field_does_not_take_are_refused() {
    let pdf = form_pdf();
    for (label, value) in [
        ("serial", "12345"),
        ("Full name", "two\nlines"),
        ("agree", "yes"),
        ("colour", "Green one"),
        ("country", "France"),
    ] {
        assert_eq!(
            fill_form(&pdf, &[(label, value)]).unwrap_err(),
            QpdfError::Failed,
            "{label}"
        );
    }
    // The button, the read-only field, the hidden ones, and past the end.
    for field in [6, 8, 9, 99] {
        let transform = Transform::FillForm {
            answers: vec![Answer {
                field,
                value: "x".into(),
            }],
        };
        assert_eq!(
            transform_bytes(&pdf, &transform, 1 << 20).unwrap_err(),
            QpdfError::OutsideDocument,
            "{field}"
        );
    }
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn a_form_that_contains_itself_is_refused_not_followed() {
    let pdf = pdf_of(&[
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 9 9] >>",
        "<< /T (a) /Kids [4 0 R 4 0 R] >>",
    ]);
    assert_eq!(
        transform_bytes(&pdf, &Transform::ReadForm, 1 << 20).unwrap_err(),
        QpdfError::Failed
    );
}

/// [`secrets`] with nothing in streams of its own, and other parts of the
/// document pointing at what the second page had. `catalog` and `first` are
/// added to the catalog and to the first page; `extra` follows as objects 17
/// and up.
fn pointed_at(catalog: &str, first: &str, extra: &[&str]) -> Vec<u8> {
    let font = "/Font << /F1 10 0 R >>";
    let text = |words: &str| stream(&format!("BT /F1 12 Tf 72 700 Td ({words}) Tj ET"));
    let mut objects: Vec<String> = vec![
        format!(
            "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [8 0 R 13 0 R] >> \
             /StructTreeRoot 9 0 R {catalog} >>"
        ),
        format!(
            "<< /Type /Pages /Kids [3 0 R 4 0 R 15 0 R] /Count 3 /MediaBox [0 0 612 792] \
             /Resources << {font} >> >>"
        ),
        format!("<< /Type /Page /Parent 2 0 R /Contents 5 0 R {first} >>"),
        "<< /Type /Page /Parent 2 0 R /Contents 6 0 R /Annots [7 0 R 12 0 R] >>".into(),
        text("Public one"),
        text("Secret page"),
        // A comment, and a field with the widget 12, and 14 that no page shows.
        "<< /Type /Annot /Subtype /Text /Rect [0 0 9 9] /Contents (Secret note) \
         /Popup << /Type /Annot /Subtype /Popup /Contents (Secret popup) >> >>"
            .into(),
        "<< /T (group) /V (Secret group) /FT /Tx /Kids [12 0 R 14 0 R] >>".into(),
        "<< /Type /StructTreeRoot /K [11 0 R] >>".into(),
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>".into(),
        "<< /S /Document /P 9 0 R /K [<< /S /P /P 11 0 R /ActualText (Secret alt) /Pg 4 0 R \
         /K 0 >>] /Alt (Secret whole) >>"
            .into(),
        "<< /Type /Annot /Subtype /Widget /Parent 8 0 R /T (part) /V (Secret part) \
         /Rect [72 600 300 620] >>"
            .into(),
        "<< /T (other) /V (Public value) /FT /Tx >>".into(),
        "<< /Type /Annot /Subtype /Widget /Parent 8 0 R /V (Secret loose) >>".into(),
        "<< /Type /Page /Parent 2 0 R /Contents 16 0 R >>".into(),
        text("Public three"),
    ];
    objects.extend(extra.iter().map(|object| (*object).to_owned()));
    let objects: Vec<&str> = objects.iter().map(String::as_str).collect();
    pdf_with(&objects, "")
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn what_a_redacted_page_had_is_gone_even_if_something_else_points_at_it() {
    require_qpdf();
    let link = |action: &str| {
        format!("/Annots [<< /Type /Annot /Subtype /Link /Rect [0 0 9 9] /A << {action} >> >>]")
    };
    let outlines = "<< /Type /Outlines /First 18 0 R /Last 18 0 R /Count 1 >>";
    let bookmark = |target: &str| format!("<< /Title (Chapter) /Parent 17 0 R {target} >>");
    // A structure element that the structure tree does not list.
    let stray = "<< /Type /StructElem /S /P /P 9 0 R /ActualText (Secret stray) >>";
    let cases: Vec<(&str, Vec<u8>)> = vec![
        ("nothing", pointed_at("", "", &[])),
        (
            "a bookmark's structure element",
            pointed_at(
                "/Outlines 17 0 R",
                "",
                &[outlines, &bookmark("/Dest [4 0 R /Fit] /SE 11 0 R")],
            ),
        ),
        (
            "a bookmark's stray structure element",
            pointed_at(
                "/Outlines 17 0 R",
                "",
                &[outlines, &bookmark("/Dest [4 0 R /Fit] /SE 19 0 R"), stray],
            ),
        ),
        (
            "a link's structure destination",
            pointed_at("", &link("/S /GoTo /D [4 0 R /Fit] /SD [11 0 R /Fit]"), &[]),
        ),
        (
            "a named structure destination",
            pointed_at(
                "/Dests << /There << /D [4 0 R /Fit] /SD [17 0 R /Fit] >> >>",
                "",
                &["<< /S /P /P 9 0 R /ActualText (Secret untyped) >>"],
            ),
        ),
        (
            "a button that resets the field",
            pointed_at("", &link("/S /ResetForm /Fields [8 0 R 12 0 R]"), &[]),
        ),
        (
            "a button that hides the widget",
            pointed_at("", &link("/S /Hide /T [12 0 R]"), &[]),
        ),
        (
            "a reply to the comment",
            pointed_at(
                "",
                "/Annots [<< /Type /Annot /Subtype /Text /Rect [0 0 9 9] /Contents (Public reply) \
                 /IRT 7 0 R >>]",
                &[],
            ),
        ),
        (
            "a button that resets a widget no page shows",
            pointed_at("", &link("/S /ResetForm /Fields [14 0 R]"), &[]),
        ),
    ];
    for (name, input) in cases {
        let (status, output) = redact_job(&input, &redaction(2), "");
        assert_eq!(status, ServiceStatus::Transformed, "{name}");
        let everything = readable(&output);
        let text = String::from_utf8_lossy(&everything);
        let left: Vec<&str> = text
            .match_indices("Secret")
            .map(|(at, _)| text.get(at..at + 14).unwrap_or("Secret"))
            .collect();
        assert!(left.is_empty(), "{name}: {left:?}");
        assert_eq!(count(&everything, b"Public one"), 1, "{name}");
        assert_eq!(count(&everything, b"Public value"), 1, "{name}");
        assert_eq!(page_count_of(&output), 3, "{name}");
    }
}

#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn what_an_unmarked_page_shows_is_kept() {
    require_qpdf();
    // One field with a widget on each page: the first page still shows its
    // value. A page listed among the annotations, and in the structure tree,
    // is not emptied.
    let text = |words: &str| stream(&format!("BT /F1 12 Tf 72 700 Td ({words}) Tj ET"));
    let input = pdf_with(
        &[
            "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [8 0 R] >> \
             /StructTreeRoot << /K [3 0 R 10 0 R] >> >>",
            "<< /Type /Pages /Kids [3 0 R 4 0 R 11 0 R] /Count 3 /MediaBox [0 0 612 792] \
             /Resources << /Font << /F1 7 0 R >> >> >>",
            "<< /Type /Page /Parent 2 0 R /Contents 5 0 R /Annots [9 0 R] >>",
            "<< /Type /Page /Parent 2 0 R /Contents 6 0 R /Annots [3 0 R 10 0 R 1 0 R 4 0 R] >>",
            &text("Public one"),
            &text("Secret page"),
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "<< /T (both) /V (Public both) /FT /Tx /Kids [9 0 R 10 0 R] >>",
            "<< /Type /Annot /Subtype /Widget /Parent 8 0 R /Rect [72 600 300 620] \
             /TU (Public label) >>",
            "<< /Type /Annot /Subtype /Widget /Parent 8 0 R /Rect [72 600 300 620] \
             /TU (Secret label) >>",
            "<< /Type /Page /Parent 2 0 R >>",
        ],
        "",
    );
    let (status, output) = redact_job(&input, &redaction(2), "");
    assert_eq!(status, ServiceStatus::Transformed);
    let everything = readable(&output);
    assert_eq!(count(&everything, b"Secret"), 0);
    for kept in [&b"Public one"[..], b"Public both", b"Public label"] {
        assert_eq!(
            count(&everything, kept),
            1,
            "{}",
            String::from_utf8_lossy(kept)
        );
    }
    assert_eq!(page_count_of(&output), 3);
}

/// A PDF cut off before its cross-reference table has no trailer. qpdf makes
/// one up, and its writer puts `/Size` in the result only if that has it:
/// Compress then wrote a file nothing could open, and Repair one that was
/// still damaged.
#[test]
#[ignore = "needs qpdf built in; run python scripts/fetch_qpdf.py"]
fn a_pdf_without_its_end_is_repaired_whole_and_can_be_compressed() {
    require_qpdf();
    let whole = fs::read(corpus("valid/pdf/two-pages-flate.pdf")).unwrap();
    let end = whole.windows(5).rposition(|w| w == b"\nxref").unwrap();
    let cut = &whole[..end];
    let compress = Transform::Compress {
        level: CompressLevel::Balanced,
    };

    let repaired = transform_bytes(cut, &Transform::Rewrite, u64::MAX).unwrap();
    assert_eq!(repaired.pages, 2);
    assert_eq!(repaired.outcome, paperwarden_qpdf::Outcome::Repaired);
    // Nothing is left to repair.
    let again = transform_bytes(&repaired.bytes, &Transform::Rewrite, u64::MAX).unwrap();
    assert_eq!(again.outcome, paperwarden_qpdf::Outcome::Clean);

    for input in [cut, &repaired.bytes[..]] {
        let small = transform_bytes(input, &compress, u64::MAX).unwrap();
        assert_eq!(small.pages, 2);
        precheck(&small.bytes);
        let reread = transform_bytes(&small.bytes, &Transform::Rewrite, u64::MAX).unwrap();
        assert_eq!(reread.outcome, paperwarden_qpdf::Outcome::Clean);
    }
}
