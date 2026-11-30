//! Opening a file the user picked (#89).
//!
//! The platform's picker (Storage Access Framework on Android, Files on iOS)
//! grants read access to the user's file, never a path the core may keep. So
//! the platform adapter copies its bytes, and only its bytes, into a
//! destination this module prepares: an empty file in a fresh workspace in
//! app-private storage. The adapter reads the original and never writes it.
//!
//! Rust owns the copy's bounds and lifetime: the destination is created here,
//! [`PickedCopy::verify`] refuses anything that is not a regular file within
//! the job input limit, and the workspace is removed by
//! [`PickedCopy::close`], when the handle is dropped, or by
//! [`recover_picked_copies`] after a crash.

use std::fs::{self, OpenOptions};
use std::io;
use std::path::{Path, PathBuf};

use flutter_rust_bridge::frb;
use paperwarden_core::{JobLimits, Workspace};

use super::probe::{BridgeError, BridgeErrorKind};
use super::render::job_id;

/// The copy's file name. The picked file's own name is never used as a path.
const COPY_NAME: &str = "document.pdf";

/// A private copy of a picked file: where the platform writes it, and the
/// workspace that holds it.
#[frb(opaque)]
#[derive(Debug)]
pub struct PickedCopy {
    workspace: Workspace,
    destination: PathBuf,
    max_bytes: u64,
}

/// Prepares a private copy in a fresh workspace inside `picked_dir`, an
/// absolute app-private directory used for nothing else.
///
/// # Errors
///
/// - [`BridgeErrorKind::InvalidInput`] if `picked_dir` is relative, a link or
///   a file, or the workspace or its empty destination cannot be created.
pub fn prepare_picked_copy(picked_dir: String) -> Result<PickedCopy, BridgeError> {
    prepare(
        Path::new(&picked_dir),
        JobLimits::default().max_input_bytes(),
    )
}

/// Removes copies left in `picked_dir` by a crash, and returns how many were
/// removed. Run it at startup, before anything is picked.
///
/// # Errors
///
/// - [`BridgeErrorKind::InvalidInput`] if `picked_dir` is a link or a file,
///   or cannot be read.
pub fn recover_picked_copies(picked_dir: String) -> Result<u32, BridgeError> {
    let report = Workspace::recover_stale(Path::new(&picked_dir)).map_err(invalid)?;
    Ok(u32::try_from(report.removed).unwrap_or(u32::MAX))
}

impl PickedCopy {
    /// The empty file the platform writes the picked file's bytes to.
    #[frb(sync)]
    pub fn destination(&self) -> String {
        self.destination.to_string_lossy().into_owned()
    }

    /// The most bytes the copy may hold: the job input limit. The platform
    /// stops copying past it; [`verify`](Self::verify) checks it regardless.
    #[frb(sync)]
    pub fn max_bytes(&self) -> u64 {
        self.max_bytes
    }

    /// Checks the platform's copy and returns its size.
    ///
    /// # Errors
    ///
    /// - [`BridgeErrorKind::Unreadable`] if the destination is gone or no
    ///   longer a regular file.
    /// - [`BridgeErrorKind::Refused`] if it holds more than
    ///   [`max_bytes`](Self::max_bytes).
    pub fn verify(&self) -> Result<u64, BridgeError> {
        let metadata = fs::symlink_metadata(&self.destination).map_err(|error| BridgeError {
            kind: BridgeErrorKind::Unreadable,
            message: format!("the copy is missing: {}", error.kind()),
        })?;
        if !metadata.file_type().is_file() {
            return Err(BridgeError {
                kind: BridgeErrorKind::Unreadable,
                message: "the copy is not a regular file".to_owned(),
            });
        }
        if metadata.len() > self.max_bytes {
            return Err(BridgeError {
                kind: BridgeErrorKind::Refused,
                message: format!("the file is larger than {} bytes", self.max_bytes),
            });
        }
        Ok(metadata.len())
    }

    /// Removes the copy and its workspace. Idempotent; dropping the handle
    /// does the same.
    ///
    /// # Errors
    ///
    /// - [`BridgeErrorKind::InvalidInput`] if the workspace exists but cannot
    ///   be removed; removal is retried on drop and at the next recovery.
    #[frb(sync)]
    pub fn close(&mut self) -> Result<(), BridgeError> {
        self.workspace.cleanup().map_err(invalid)
    }
}

fn prepare(picked_dir: &Path, max_bytes: u64) -> Result<PickedCopy, BridgeError> {
    let workspace = Workspace::create(picked_dir, &job_id("open")?).map_err(invalid)?;
    let destination = workspace.input_dir().join(COPY_NAME);
    create_empty(&destination).map_err(invalid)?;
    Ok(PickedCopy {
        workspace,
        destination,
        max_bytes,
    })
}

/// Creates the empty destination, readable only by the app, failing if
/// anything already exists there.
fn create_empty(path: &Path) -> io::Result<()> {
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options.open(path).map(drop)
}

fn invalid(error: io::Error) -> BridgeError {
    BridgeError::invalid_input(format!("picked copy: {error}"))
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used, clippy::indexing_slicing)]
mod tests {
    use super::*;
    use std::sync::atomic::Ordering;

    use super::super::render::NEXT_JOB;

    struct Dir(PathBuf);

    impl Dir {
        fn new(name: &str) -> Self {
            let path = std::env::temp_dir().join(format!(
                "pw-picked-{name}-{}-{}",
                std::process::id(),
                NEXT_JOB.fetch_add(1, Ordering::Relaxed)
            ));
            let _ = fs::remove_dir_all(&path);
            Self(path)
        }

        fn string(&self) -> String {
            self.0.to_string_lossy().into_owned()
        }

        fn entries(&self) -> Vec<PathBuf> {
            fs::read_dir(&self.0)
                .map(|entries| entries.filter_map(Result::ok).map(|e| e.path()).collect())
                .unwrap_or_default()
        }
    }

    impl Drop for Dir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn the_destination_is_an_empty_file_in_a_fresh_workspace() {
        let dir = Dir::new("fresh");
        let first = prepare_picked_copy(dir.string()).unwrap();
        let second = prepare_picked_copy(dir.string()).unwrap();
        let destination = PathBuf::from(first.destination());
        assert!(destination.starts_with(&dir.0));
        assert_eq!(destination.file_name().unwrap(), COPY_NAME);
        assert_eq!(fs::metadata(&destination).unwrap().len(), 0);
        assert_ne!(first.destination(), second.destination());
        assert_eq!(first.max_bytes(), JobLimits::default().max_input_bytes());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&destination).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o600);
        }
    }

    #[test]
    fn a_copy_within_the_limit_verifies_with_its_size() {
        let dir = Dir::new("within");
        let copy = prepare(&dir.0, 8).unwrap();
        fs::write(copy.destination(), b"%PDF-1.7").unwrap();
        assert_eq!(copy.verify().unwrap(), 8);
    }

    #[test]
    fn a_copy_past_the_limit_is_refused() {
        let dir = Dir::new("past");
        let copy = prepare(&dir.0, 8).unwrap();
        fs::write(copy.destination(), b"%PDF-1.7\n").unwrap();
        assert_eq!(copy.verify().unwrap_err().kind, BridgeErrorKind::Refused);
    }

    #[test]
    fn a_missing_copy_is_unreadable() {
        let dir = Dir::new("missing");
        let copy = prepare(&dir.0, 8).unwrap();
        fs::remove_file(copy.destination()).unwrap();
        assert_eq!(copy.verify().unwrap_err().kind, BridgeErrorKind::Unreadable);
    }

    #[cfg(unix)]
    #[test]
    fn a_copy_replaced_by_a_link_is_unreadable() {
        let dir = Dir::new("link");
        let copy = prepare(&dir.0, 1 << 20).unwrap();
        let elsewhere = dir.0.join("elsewhere.pdf");
        fs::write(&elsewhere, b"%PDF-1.7").unwrap();
        fs::remove_file(copy.destination()).unwrap();
        std::os::unix::fs::symlink(&elsewhere, copy.destination()).unwrap();
        assert_eq!(copy.verify().unwrap_err().kind, BridgeErrorKind::Unreadable);
    }

    #[test]
    fn close_and_drop_remove_the_copy() {
        let dir = Dir::new("close");
        let mut closed = prepare_picked_copy(dir.string()).unwrap();
        fs::write(closed.destination(), b"%PDF-1.7").unwrap();
        closed.close().unwrap();
        closed.close().unwrap();
        assert!(dir.entries().is_empty(), "left: {:?}", dir.entries());

        let dropped = prepare_picked_copy(dir.string()).unwrap();
        fs::write(dropped.destination(), b"%PDF-1.7").unwrap();
        drop(dropped);
        assert!(dir.entries().is_empty(), "left: {:?}", dir.entries());
    }

    #[test]
    fn recovery_removes_copies_left_by_a_crash_and_nothing_else() {
        let dir = Dir::new("recover");
        let copy = prepare_picked_copy(dir.string()).unwrap();
        fs::write(copy.destination(), b"%PDF-1.7").unwrap();
        // A crash: the handle is never dropped.
        let _crashed = std::mem::ManuallyDrop::new(copy);
        fs::write(dir.0.join("unrelated"), b"kept").unwrap();
        assert_eq!(recover_picked_copies(dir.string()).unwrap(), 1);
        assert_eq!(dir.entries(), vec![dir.0.join("unrelated")]);
    }

    #[test]
    fn recovery_of_a_directory_never_created_removes_nothing() {
        let dir = Dir::new("never");
        assert_eq!(recover_picked_copies(dir.string()).unwrap(), 0);
    }

    #[test]
    fn a_relative_directory_is_invalid() {
        let error = prepare_picked_copy("picked".to_owned()).unwrap_err();
        assert_eq!(error.kind, BridgeErrorKind::InvalidInput);
    }
}
