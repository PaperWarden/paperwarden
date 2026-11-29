//! Jobs over an ordered list of inputs (#82), through the public API only.
//!
//! Every input is staged into the job's own workspace and validated by
//! content, the inputs share the job's input limit, and every staged copy is
//! removed whatever the outcome (PRODUCT_INVARIANTS.md 8 and 9).

#![cfg(test)]

mod support;

use paperwarden_core::engine::{EngineError, ProcessContext};
use paperwarden_core::runner::MAX_INPUTS;
use paperwarden_core::validation::{MagicBytes, Rejection};
use paperwarden_core::{
    CancellationToken, JobError, JobId, JobLimits, JobRunner, JobState, Operation, Outcome,
    ReadyJob,
};
use std::cell::Cell;
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;
use support::{FnProcessor, FnVerifier};

const SIGNATURE: &[u8] = b"%PWT-";

struct Fixture {
    root: PathBuf,
    work_root: PathBuf,
    inputs: Vec<(PathBuf, Vec<u8>)>,
}

impl Fixture {
    /// One file per entry of `contents`, named like PDFs but validated by
    /// content.
    fn new(name: &str, contents: &[&[u8]]) -> Self {
        let root = support::unique_root(name);
        fs::create_dir_all(&root).expect("create test root");
        let inputs = contents
            .iter()
            .enumerate()
            .map(|(index, content)| {
                let path = root.join(format!("original-{index}.pdf"));
                fs::write(&path, content).expect("write input");
                (path, content.to_vec())
            })
            .collect();
        Self {
            work_root: root.join("jobs"),
            root,
            inputs,
        }
    }

    fn paths(&self) -> Vec<&Path> {
        self.inputs.iter().map(|(path, _)| path.as_path()).collect()
    }

    fn runner(&self, limits: JobLimits) -> JobRunner {
        JobRunner::new(&self.work_root, limits)
    }

    /// Asserts every original is untouched and no workspace remains.
    fn assert_clean(&self) {
        for (path, content) in &self.inputs {
            assert_eq!(&fs::read(path).expect("read input"), content);
        }
        let leftovers: Vec<_> = fs::read_dir(&self.work_root)
            .map(|entries| entries.filter_map(Result::ok).map(|e| e.path()).collect())
            .unwrap_or_default();
        assert!(
            leftovers.is_empty(),
            "workspaces left behind: {leftovers:?}"
        );
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn limits(max_input: u64) -> JobLimits {
    JobLimits::new(max_input, 1 << 20, Duration::from_secs(30)).expect("limits")
}

/// Writes every staged input, in order, to the output.
fn concatenate(context: &mut ProcessContext<'_>) -> Result<(), EngineError> {
    let mut all = Vec::new();
    for input in context.inputs() {
        fs::File::open(input.path())?.read_to_end(&mut all)?;
    }
    context.create_output()?.write_all(&all)?;
    Ok(())
}

fn accept(_: &Path, _: u64) -> Result<(), Rejection> {
    Ok(())
}

fn run_many(
    fixture: &Fixture,
    runner: &JobRunner,
    inputs: &[&Path],
    processor: &FnProcessor<impl Fn(&mut ProcessContext<'_>) -> Result<(), EngineError>>,
    cancel: &CancellationToken,
) -> Result<ReadyJob, paperwarden_core::JobReport> {
    let validator = MagicBytes::new(0, SIGNATURE);
    let verifier = FnVerifier(accept);
    let operation = Operation {
        validator: &validator,
        processor,
        verifier: &verifier,
    };
    let _ = fixture;
    runner.run_many(
        JobId::new("many-1").expect("id"),
        inputs,
        &operation,
        cancel,
    )
}

fn stopped(result: Result<ReadyJob, paperwarden_core::JobReport>) -> JobError {
    match result {
        Ok(_) => panic!("job unexpectedly became ready"),
        Err(report) => {
            assert_eq!(report.state, JobState::Cleaned);
            match report.outcome {
                Outcome::Stopped(error) => error,
                other => panic!("job ended as {other:?}"),
            }
        }
    }
}

#[test]
fn inputs_are_staged_in_order_and_the_result_is_exported() {
    let fixture = Fixture::new("order", &[b"%PWT-one|", b"%PWT-two|", b"%PWT-three"]);
    let seen = Cell::new(0);
    let processor = FnProcessor(|context: &mut ProcessContext<'_>| {
        let inputs = context.inputs();
        assert_eq!(inputs.len(), 3);
        // The first input is also the job's input, as for a single-input job.
        assert_eq!(inputs[0].path(), context.input_path());
        assert_eq!(inputs[0].len(), context.input_len());
        for (index, input) in inputs.iter().enumerate() {
            // Copies inside the workspace, named without the originals' names.
            assert!(input.path().starts_with(&fixture.work_root));
            let name = input.path().file_name().unwrap().to_string_lossy();
            assert!(!name.contains("original"), "{name}");
            assert_eq!(input.len(), fixture.inputs[index].1.len() as u64);
        }
        seen.set(inputs.len());
        concatenate(context)
    });
    let mut ready = run_many(
        &fixture,
        &fixture.runner(limits(1 << 20)),
        &fixture.paths(),
        &processor,
        &CancellationToken::new(),
    )
    .expect("job ready");
    let destination = fixture.root.join("merged.out");
    ready.export_to(&destination).expect("export");
    assert_eq!(ready.finish().outcome, Outcome::Exported);
    assert_eq!(seen.get(), 3);
    assert_eq!(
        fs::read(&destination).unwrap(),
        b"%PWT-one|%PWT-two|%PWT-three"
    );
    fixture.assert_clean();
}

#[test]
fn a_rejected_second_input_stops_the_job_before_processing() {
    let fixture = Fixture::new("rejected", &[b"%PWT-good", b"MZ not ours", b"%PWT-good"]);
    let processor = FnProcessor(|_: &mut ProcessContext<'_>| -> Result<(), EngineError> {
        panic!("processed a job with a rejected input")
    });
    let error = stopped(run_many(
        &fixture,
        &fixture.runner(limits(1 << 20)),
        &fixture.paths(),
        &processor,
        &CancellationToken::new(),
    ));
    assert!(matches!(error, JobError::InputRejected(_)), "{error:?}");
    fixture.assert_clean();
}

#[test]
fn inputs_share_the_jobs_input_limit() {
    // Each is within the 24-byte limit; together they are not.
    let fixture = Fixture::new("combined", &[b"%PWT-0123456789", b"%PWT-0123456789"]);
    let processor = FnProcessor(concatenate);
    let runner = fixture.runner(limits(24));
    for input in fixture.paths() {
        run_many(
            &fixture,
            &runner,
            &[input],
            &processor,
            &CancellationToken::new(),
        )
        .expect("one input fits")
        .finish();
    }
    let error = stopped(run_many(
        &fixture,
        &runner,
        &fixture.paths(),
        &processor,
        &CancellationToken::new(),
    ));
    assert_eq!(error, JobError::InputTooLarge { limit: 24 });
    fixture.assert_clean();
}

#[test]
fn no_inputs_or_too_many_are_refused_before_a_workspace_exists() {
    let fixture = Fixture::new("count", &[b"%PWT-x"]);
    let processor = FnProcessor(concatenate);
    let runner = fixture.runner(limits(1 << 20));
    let error = stopped(run_many(
        &fixture,
        &runner,
        &[],
        &processor,
        &CancellationToken::new(),
    ));
    assert_eq!(error, JobError::NoInputs);

    let one = fixture.paths()[0];
    let many = vec![one; MAX_INPUTS + 1];
    let error = stopped(run_many(
        &fixture,
        &runner,
        &many,
        &processor,
        &CancellationToken::new(),
    ));
    assert_eq!(error, JobError::TooManyInputs { limit: MAX_INPUTS });
    assert!(
        !fixture.work_root.exists() || fs::read_dir(&fixture.work_root).unwrap().next().is_none()
    );

    // The same file twice is two inputs, as the user chose.
    let ready = run_many(
        &fixture,
        &runner,
        &[one, one],
        &processor,
        &CancellationToken::new(),
    )
    .expect("job ready");
    assert_eq!(ready.output_len(), 12);
    ready.finish();
    fixture.assert_clean();
}

#[test]
fn a_multi_input_job_cancelled_while_processing_leaves_nothing() {
    let fixture = Fixture::new("cancel", &[b"%PWT-a", b"%PWT-b"]);
    let cancel = CancellationToken::new();
    let processor = FnProcessor(|context: &mut ProcessContext<'_>| {
        // Every input is staged when processing starts.
        assert_eq!(context.inputs().len(), 2);
        for input in context.inputs() {
            assert!(input.path().is_file());
        }
        cancel.cancel();
        context.checkpoint()?;
        concatenate(context)
    });
    let error = stopped(run_many(
        &fixture,
        &fixture.runner(limits(1 << 20)),
        &fixture.paths(),
        &processor,
        &cancel,
    ));
    assert_eq!(error, JobError::Cancelled);
    fixture.assert_clean();
}

#[test]
fn a_failed_multi_input_job_removes_every_staged_copy() {
    let fixture = Fixture::new("failed", &[b"%PWT-a", b"%PWT-b", b"%PWT-c"]);
    let staged = std::cell::RefCell::new(Vec::new());
    let processor = FnProcessor(
        |context: &mut ProcessContext<'_>| -> Result<(), EngineError> {
            staged.replace(
                context
                    .inputs()
                    .iter()
                    .map(|i| i.path().to_path_buf())
                    .collect(),
            );
            Err(EngineError::Failed("the engine gave up"))
        },
    );
    let error = stopped(run_many(
        &fixture,
        &fixture.runner(limits(1 << 20)),
        &fixture.paths(),
        &processor,
        &CancellationToken::new(),
    ));
    assert_eq!(error, JobError::EngineFailed("the engine gave up"));
    let staged = staged.into_inner();
    assert_eq!(staged.len(), 3);
    for path in staged {
        assert!(!path.exists(), "{path:?} left behind");
    }
    fixture.assert_clean();
}

#[test]
fn a_single_input_job_sees_one_input() {
    let fixture = Fixture::new("single", &[b"%PWT-solo"]);
    let validator = MagicBytes::new(0, SIGNATURE);
    let processor = FnProcessor(|context: &mut ProcessContext<'_>| {
        assert_eq!(context.inputs().len(), 1);
        concatenate(context)
    });
    let verifier = FnVerifier(accept);
    let operation = Operation {
        validator: &validator,
        processor: &processor,
        verifier: &verifier,
    };
    fixture
        .runner(limits(1 << 20))
        .run(
            JobId::new("single-1").expect("id"),
            fixture.paths()[0],
            &operation,
            &CancellationToken::new(),
        )
        .expect("job ready")
        .finish();
    fixture.assert_clean();
}
