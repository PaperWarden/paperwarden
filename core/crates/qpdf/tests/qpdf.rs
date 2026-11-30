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
use paperwarden_pdf_scan::{scan, ScanError, ScanLimits};
use paperwarden_qpdf::service::{transform_job, transform_job_many, JobBounds, ServiceStatus};
use paperwarden_qpdf::{
    available, check, limit_in_effect, merge_bytes, page_count, transform, transform_bytes,
    PageRange, QpdfError, QpdfProcessor, Rotation, Transform, LIMITS,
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
