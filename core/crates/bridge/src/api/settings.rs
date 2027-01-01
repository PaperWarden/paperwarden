//! The app's settings and their manual backup (#64, ADR-0006).
//!
//! [`open_settings`] opens PaperWarden's local database (`paperwarden-store`)
//! at a path in app-private storage that is excluded from backups; the
//! platform chooses the directory. Settings are read and written by key under
//! the store's rules. A backup is exported as bytes for the platform to save
//! where the user picks, and imported in two steps: [`SettingsStore::preview_backup`]
//! checks the file and lists what would change, and
//! [`SettingsStore::apply_backup`] writes exactly the previewed backup.

use std::path::Path;
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use flutter_rust_bridge::frb;
use paperwarden_store::{
    parse_backup, Backup, BackupError, Change, DocumentSource, HistoryOutcome, JobRecord, PinCheck,
    Protection, Store, StoreError,
};

use super::probe::{BridgeError, BridgeErrorKind};
use super::render::job_id;

/// The open settings database.
#[frb(opaque)]
#[derive(Debug)]
pub struct SettingsStore {
    // A SQLite connection is used by one thread at a time.
    inner: Mutex<Inner>,
}

#[derive(Debug)]
struct Inner {
    store: Store,
    /// The last previewed backup, applied by [`SettingsStore::apply_backup`].
    previewed: Option<Backup>,
}

/// Opens, or creates, the database at `path`, an absolute path in
/// app-private storage.
///
/// # Errors
///
/// - [`BridgeErrorKind::InvalidInput`] for a relative path.
/// - [`BridgeErrorKind::Storage`] if the database cannot be opened or was
///   written by a newer app version (it is then left unchanged).
pub fn open_settings(path: String) -> Result<SettingsStore, BridgeError> {
    let path = Path::new(&path);
    if !path.is_absolute() {
        return Err(BridgeError::invalid_input("the database path is relative"));
    }
    let store = Store::open(path).map_err(|error| BridgeError {
        kind: BridgeErrorKind::Storage,
        message: error.safe_message(),
    })?;
    Ok(SettingsStore {
        inner: Mutex::new(Inner {
            store,
            previewed: None,
        }),
    })
}

/// How job history behaves (#63).
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct HistoryPrefs {
    /// Whether finished jobs are recorded at all.
    pub enabled: bool,
    /// Whether entries keep the file name shown to the user.
    pub file_names: bool,
}

/// What App Lock is set to.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct LockPrefs {
    /// Whether a PIN is set.
    pub enabled: bool,
    /// Whether fingerprint or face unlock may be used instead.
    pub biometric: bool,
}

/// The answer to a PIN.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct PinResult {
    /// Whether the PIN was right.
    pub correct: bool,
    /// Seconds until the next PIN may be tried.
    pub wait_seconds: u32,
}

/// One entry of the job history: a result the user saved.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct HistoryEntry {
    /// The tool, as the app names it.
    pub operation: String,
    /// The file's name, unless names are not kept.
    pub name: Option<String>,
    /// When, in seconds since the Unix epoch.
    pub at: i64,
}

/// How a document came to be remembered (ADR-0009).
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum LibrarySource {
    /// The user opened it.
    Opened,
    /// A tool made it.
    Made,
    /// The scanner made it.
    Scanned,
    /// "Put on guard" made it: a protected copy.
    Guarded,
}

/// A batch's steps, saved to run again.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct SavedWorkflow {
    /// The name the user gave it.
    pub name: String,
    /// The steps, as JSON the app wrote. It can come from a backup file, so
    /// the app checks it before use.
    pub steps: String,
}

/// A remembered document: a reference, never a copy (ADR-0009).
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct LibraryDocument {
    /// Its number.
    pub id: i64,
    /// Where the platform finds it.
    pub address: String,
    /// Its name, for display.
    pub name: String,
    /// How it came here.
    pub source: LibrarySource,
    /// The folder the user put it in.
    pub folder: Option<String>,
    /// When it was last used, in seconds since the Unix epoch.
    pub used_at: i64,
    /// If it is guarded, how many places were blacked out.
    pub blacked_out: u32,
    /// If it is guarded, whether its hidden details were removed.
    pub cleaned: bool,
    /// If it is guarded, whether it asks for a password.
    pub locked: bool,
}

/// Now, in seconds since the Unix epoch.
fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()
        .and_then(|since| i64::try_from(since.as_secs()).ok())
        .unwrap_or_default()
}

/// What kind of change an import would make.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum BackupChangeKind {
    /// A setting that does not exist yet.
    AddSetting,
    /// A setting whose value would change.
    ChangeSetting,
    /// A saved workflow that does not exist yet.
    AddWorkflow,
    /// A saved workflow that would be replaced.
    ReplaceWorkflow,
}

/// One change an import would make, for the user to confirm.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct BackupChange {
    /// What kind of change.
    pub kind: BackupChangeKind,
    /// The setting's key or the workflow's name.
    pub name: String,
    /// A changed setting's current value.
    pub from: Option<String>,
    /// A setting's imported value.
    pub to: Option<String>,
}

/// Why a backup file was refused, for Dart to word.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum BackupRefusal {
    /// The file is too large to be a backup.
    TooLarge,
    /// The file is not a PaperWarden backup.
    NotABackup,
    /// The backup was made by a newer version of PaperWarden.
    NewerVersion,
    /// The backup has too many entries, or one that breaks the rules.
    InvalidEntry,
}

/// What checking a backup file found: the changes it would make, or why it
/// was refused.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct BackupPreview {
    /// Why the file was refused; `None` if it can be applied.
    pub refusal: Option<BackupRefusal>,
    /// What applying it would change. Empty when refused, or when nothing
    /// would change.
    pub changes: Vec<BackupChange>,
}

fn pin_result(check: PinCheck) -> PinResult {
    let (correct, wait_seconds) = match check {
        PinCheck::Correct => (true, 0),
        PinCheck::Wrong(wait) | PinCheck::TooSoon(wait) => (false, wait),
    };
    PinResult {
        correct,
        wait_seconds,
    }
}

impl SettingsStore {
    fn lock(&self) -> Result<std::sync::MutexGuard<'_, Inner>, BridgeError> {
        self.inner.lock().map_err(|_| BridgeError {
            kind: BridgeErrorKind::Storage,
            message: "the database is unavailable after an earlier failure".to_owned(),
        })
    }

    /// A setting's value, or `None` if it was never set.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::InvalidInput`] for a malformed key, or
    /// [`BridgeErrorKind::Storage`] for a database error.
    #[frb(sync)]
    pub fn value(&self, key: String) -> Result<Option<String>, BridgeError> {
        self.lock()?.store.setting(&key).map_err(store_error)
    }

    /// Stores a setting.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::InvalidInput`] for a malformed key or an oversized
    /// value, or [`BridgeErrorKind::Storage`] for a database error.
    #[frb(sync)]
    pub fn set_value(&self, key: String, value: String) -> Result<(), BridgeError> {
        self.lock()?
            .store
            .set_setting(&key, &value)
            .map_err(store_error)
    }

    /// Removes a setting, so its default applies again.
    ///
    /// # Errors
    ///
    /// As [`set_value`](Self::set_value).
    #[frb(sync)]
    pub fn remove_value(&self, key: String) -> Result<(), BridgeError> {
        self.lock()?.store.remove_setting(&key).map_err(store_error)
    }

    /// What App Lock is set to.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] on a database error.
    #[frb(sync)]
    pub fn lock_prefs(&self) -> Result<LockPrefs, BridgeError> {
        let lock = self.lock()?.store.lock_settings().map_err(store_error)?;
        Ok(LockPrefs {
            enabled: lock.enabled,
            biometric: lock.biometric,
        })
    }

    /// Checks `pin`. Wrong PINs are counted, and after a few of them each
    /// try must wait. Slow on purpose, so not `sync`.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] on a database error.
    pub fn check_pin(&self, pin: String) -> Result<PinResult, BridgeError> {
        Ok(pin_result(
            self.lock()?
                .store
                .check_pin(&pin, now())
                .map_err(store_error)?,
        ))
    }

    /// Seconds until a PIN may be tried.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] on a database error.
    #[frb(sync)]
    pub fn pin_wait(&self) -> Result<u32, BridgeError> {
        self.lock()?.store.pin_wait(now()).map_err(store_error)
    }

    /// Sets the PIN to `new`, if `current` is the PIN set now. Without one,
    /// `current` does not matter.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::InvalidInput`] unless `new` is 4 to 12 digits, or
    /// [`BridgeErrorKind::Storage`] on a database error.
    pub fn set_pin(&self, current: String, new: String) -> Result<PinResult, BridgeError> {
        let mut inner = self.lock()?;
        let result = inner.store.check_pin(&current, now());
        let result = pin_result(result.map_err(store_error)?);
        if result.correct {
            inner.store.set_pin(&new).map_err(store_error)?;
        }
        Ok(result)
    }

    /// Turns App Lock off, if `current` is the PIN.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] on a database error.
    pub fn remove_pin(&self, current: String) -> Result<PinResult, BridgeError> {
        let mut inner = self.lock()?;
        let result = inner.store.check_pin(&current, now());
        let result = pin_result(result.map_err(store_error)?);
        if result.correct {
            inner.store.remove_lock().map_err(store_error)?;
        }
        Ok(result)
    }

    /// Allows or refuses fingerprint and face unlock.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] on a database error.
    pub fn set_lock_biometric(&self, allowed: bool) -> Result<(), BridgeError> {
        self.lock()?
            .store
            .set_lock_biometric(allowed)
            .map_err(store_error)
    }

    /// How job history behaves now (#63).
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] on a database error.
    pub fn history_prefs(&self) -> Result<HistoryPrefs, BridgeError> {
        let settings = self.lock()?.store.history_settings().map_err(store_error)?;
        Ok(HistoryPrefs {
            enabled: settings.enabled,
            file_names: settings.file_names,
        })
    }

    /// Turns job history on or off. Existing entries stay until cleared.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] on a database error.
    pub fn set_history_enabled(&self, enabled: bool) -> Result<(), BridgeError> {
        self.lock()?
            .store
            .set_history_enabled(enabled)
            .map_err(store_error)
    }

    /// Keeps or hides file names. Hiding also removes names already saved.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] on a database error.
    pub fn set_history_file_names(&self, keep: bool) -> Result<(), BridgeError> {
        self.lock()?
            .store
            .set_history_file_names(keep)
            .map_err(store_error)
    }

    /// Deletes the whole job history, leaving no trace in the database files.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] on a database error.
    pub fn clear_history(&self) -> Result<(), BridgeError> {
        self.lock()?.store.clear_job_history().map_err(store_error)
    }

    /// How many entries the job history holds.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] on a database error.
    pub fn history_count(&self) -> Result<u32, BridgeError> {
        let jobs = self
            .lock()?
            .store
            .recent_jobs(u32::MAX)
            .map_err(store_error)?;
        Ok(u32::try_from(jobs.len()).unwrap_or(u32::MAX))
    }

    /// Records that the user saved a result `operation` made, as `name`. The
    /// history settings apply: with history off nothing is written.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::InvalidInput`] for an oversized field, or
    /// [`BridgeErrorKind::Storage`] on a database error.
    pub fn record_saved(&self, operation: String, name: String) -> Result<(), BridgeError> {
        let at = now();
        let record = JobRecord {
            job_id: job_id("saved")?.as_str().to_owned(),
            operation,
            outcome: HistoryOutcome::Exported,
            started_at: at,
            finished_at: at,
            display_name: Some(name.chars().take(60).collect()),
        };
        self.lock()?.store.record_job(&record).map_err(store_error)
    }

    /// The job history, newest first.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] on a database error.
    pub fn history(&self) -> Result<Vec<HistoryEntry>, BridgeError> {
        let jobs = self
            .lock()?
            .store
            .recent_jobs(u32::MAX)
            .map_err(store_error)?;
        Ok(jobs
            .into_iter()
            .map(|job| HistoryEntry {
                operation: job.operation,
                name: job.display_name,
                at: job.finished_at,
            })
            .collect())
    }

    /// Whether documents are remembered (ADR-0009).
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] on a database error.
    pub fn library_enabled(&self) -> Result<bool, BridgeError> {
        self.lock()?.store.library_enabled().map_err(store_error)
    }

    /// Turns remembering on or off; off forgets every document. Returns the
    /// addresses whose permission the platform should give back.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] on a database error.
    pub fn set_library_enabled(&self, enabled: bool) -> Result<Vec<String>, BridgeError> {
        self.lock()?
            .store
            .set_library_enabled(enabled)
            .map_err(store_error)
    }

    /// The remembered documents, last used first.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] on a database error.
    pub fn library(&self) -> Result<Vec<LibraryDocument>, BridgeError> {
        let documents = self.lock()?.store.documents().map_err(store_error)?;
        Ok(documents
            .into_iter()
            .map(|document| LibraryDocument {
                id: document.id,
                address: document.address,
                name: document.name,
                source: match document.source {
                    DocumentSource::Opened => LibrarySource::Opened,
                    DocumentSource::Made => LibrarySource::Made,
                    DocumentSource::Scanned => LibrarySource::Scanned,
                    DocumentSource::Guarded => LibrarySource::Guarded,
                },
                folder: document.folder,
                used_at: document.used_at,
                blacked_out: document.protection.blacked_out,
                cleaned: document.protection.cleaned,
                locked: document.protection.locked,
            })
            .collect())
    }

    /// Remembers a document, or that it was used again. Returns the
    /// addresses whose permission the platform should give back.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::InvalidInput`] for an empty or oversized address,
    /// or [`BridgeErrorKind::Storage`] on a database error.
    pub fn remember_document(
        &self,
        address: String,
        name: String,
        source: LibrarySource,
    ) -> Result<Vec<String>, BridgeError> {
        let source = match source {
            LibrarySource::Opened => DocumentSource::Opened,
            LibrarySource::Made => DocumentSource::Made,
            LibrarySource::Scanned => DocumentSource::Scanned,
            LibrarySource::Guarded => DocumentSource::Guarded,
        };
        self.lock()?
            .store
            .remember_document(&address, &name, source, now())
            .map_err(store_error)
    }

    /// Notes what was done to the guarded copy at `address`: how many places
    /// were blacked out, whether hidden details were removed, and whether it
    /// asks for a password.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] on a database error.
    pub fn note_protection(
        &self,
        address: String,
        blacked_out: u32,
        cleaned: bool,
        locked: bool,
    ) -> Result<(), BridgeError> {
        self.lock()?
            .store
            .note_protection(
                &address,
                Protection {
                    blacked_out,
                    cleaned,
                    locked,
                },
            )
            .map_err(store_error)
    }

    /// Puts a document in `folder`, or takes it out with `None`.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::InvalidInput`] for an empty name or full folders,
    /// or [`BridgeErrorKind::Storage`] on a database error.
    pub fn move_document(&self, id: i64, folder: Option<String>) -> Result<(), BridgeError> {
        self.lock()?
            .store
            .move_document(id, folder.as_deref())
            .map_err(store_error)
    }

    /// Forgets a document. Returns its address, if it was remembered.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] on a database error.
    pub fn forget_document(&self, id: i64) -> Result<Option<String>, BridgeError> {
        self.lock()?.store.forget_document(id).map_err(store_error)
    }

    /// The saved batches, by name.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] on a database error.
    pub fn workflows(&self) -> Result<Vec<SavedWorkflow>, BridgeError> {
        let inner = self.lock()?;
        let mut workflows = Vec::new();
        for name in inner.store.workflow_names().map_err(store_error)? {
            if let Some(steps) = inner.store.workflow(&name).map_err(store_error)? {
                workflows.push(SavedWorkflow { name, steps });
            }
        }
        Ok(workflows)
    }

    /// Saves a batch's steps, replacing the ones saved under the same name.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::InvalidInput`] for a bad name or steps that are
    /// not bounded JSON, or [`BridgeErrorKind::Storage`] on a database error.
    pub fn save_workflow(&self, name: String, steps: String) -> Result<(), BridgeError> {
        self.lock()?
            .store
            .save_workflow(&name, &steps, now())
            .map_err(store_error)
    }

    /// Deletes a saved batch.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] on a database error.
    pub fn delete_workflow(&self, name: String) -> Result<(), BridgeError> {
        self.lock()?
            .store
            .delete_workflow(&name)
            .map_err(store_error)
    }

    /// The backup file of settings and saved workflows: never job history,
    /// the search index or document content.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] for a database error.
    pub fn export_backup(&self) -> Result<Vec<u8>, BridgeError> {
        self.lock()?.store.export_backup().map_err(store_error)
    }

    /// Checks a backup file and lists what importing it would change.
    /// Nothing is written; a later [`apply_backup`](Self::apply_backup)
    /// writes exactly this backup.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::Storage`] for a database error. A file that is
    /// not an acceptable backup is not an error: it comes back as a
    /// [`BackupPreview`] with a refusal.
    pub fn preview_backup(&self, bytes: Vec<u8>) -> Result<BackupPreview, BridgeError> {
        let mut inner = self.lock()?;
        inner.previewed = None;
        let backup = match parse_backup(&bytes) {
            Ok(backup) => backup,
            Err(error) => {
                return Ok(BackupPreview {
                    refusal: Some(refusal(error)),
                    changes: Vec::new(),
                })
            }
        };
        let changes = inner
            .store
            .import_changes(&backup)
            .map_err(store_error)?
            .into_iter()
            .map(backup_change)
            .collect();
        inner.previewed = Some(backup);
        Ok(BackupPreview {
            refusal: None,
            changes,
        })
    }

    /// Writes the backup last checked by
    /// [`preview_backup`](Self::preview_backup), in one transaction, and
    /// returns how many entries changed.
    ///
    /// # Errors
    ///
    /// [`BridgeErrorKind::InvalidInput`] if nothing was previewed, or
    /// [`BridgeErrorKind::Storage`] for a database error (nothing is then
    /// written).
    pub fn apply_backup(&self) -> Result<u32, BridgeError> {
        let mut inner = self.lock()?;
        let backup = inner
            .previewed
            .take()
            .ok_or_else(|| BridgeError::invalid_input("no backup was previewed"))?;
        let changed = inner.store.apply_backup(&backup).map_err(store_error)?;
        Ok(u32::try_from(changed).unwrap_or(u32::MAX))
    }
}

fn store_error(error: StoreError) -> BridgeError {
    match error {
        StoreError::Invalid(reason) => BridgeError::invalid_input(reason),
        // Only the category and SQLite's numeric code: SQLite's own text can
        // quote stored values, and a bridge error never carries user data.
        other => BridgeError {
            kind: BridgeErrorKind::Storage,
            message: other.safe_message(),
        },
    }
}

fn refusal(error: BackupError) -> BackupRefusal {
    match error {
        BackupError::TooLarge => BackupRefusal::TooLarge,
        BackupError::NotJson | BackupError::NotABackup => BackupRefusal::NotABackup,
        BackupError::NewerVersion => BackupRefusal::NewerVersion,
        BackupError::TooManyEntries | BackupError::InvalidEntry(_) => BackupRefusal::InvalidEntry,
    }
}

fn backup_change(change: Change) -> BackupChange {
    let (kind, name, from, to) = match change {
        Change::AddSetting { key, value } => (BackupChangeKind::AddSetting, key, None, Some(value)),
        Change::ChangeSetting { key, from, to } => {
            (BackupChangeKind::ChangeSetting, key, Some(from), Some(to))
        }
        Change::AddWorkflow { name } => (BackupChangeKind::AddWorkflow, name, None, None),
        Change::ReplaceWorkflow { name } => (BackupChangeKind::ReplaceWorkflow, name, None, None),
    };
    BackupChange {
        kind,
        name,
        from,
        to,
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;
    use std::sync::atomic::Ordering;

    use super::super::render::NEXT_JOB;

    struct Dir(std::path::PathBuf);

    impl Dir {
        fn new() -> Self {
            let path = std::env::temp_dir().join(format!(
                "pw-settings-{}-{}",
                std::process::id(),
                NEXT_JOB.fetch_add(1, Ordering::Relaxed)
            ));
            std::fs::create_dir_all(&path).unwrap();
            Self(path)
        }

        fn db(&self) -> String {
            self.0.join("paperwarden.db").to_string_lossy().into_owned()
        }
    }

    impl Drop for Dir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn saved_batches_are_listed_replaced_and_deleted() {
        let dir = Dir::new();
        let store = open_settings(dir.db()).unwrap();
        store.save_workflow("Send".into(), "{}".into()).unwrap();
        store.save_workflow("Send".into(), "[1]".into()).unwrap();
        let saved = store.workflows().unwrap();
        assert_eq!(saved.len(), 1);
        assert_eq!(
            (saved[0].name.as_str(), saved[0].steps.as_str()),
            ("Send", "[1]")
        );
        let error = store.save_workflow("Bad".into(), "not json".into());
        assert_eq!(error.unwrap_err().kind, BridgeErrorKind::InvalidInput);
        store.delete_workflow("Send".into()).unwrap();
        assert!(store.workflows().unwrap().is_empty());
    }

    #[test]
    fn settings_persist_across_opens() {
        let dir = Dir::new();
        {
            let settings = open_settings(dir.db()).unwrap();
            assert_eq!(settings.value("theme".to_owned()).unwrap(), None);
            settings
                .set_value("theme".to_owned(), "dark".to_owned())
                .unwrap();
        }
        let settings = open_settings(dir.db()).unwrap();
        assert_eq!(
            settings.value("theme".to_owned()).unwrap().as_deref(),
            Some("dark")
        );
        settings.remove_value("theme".to_owned()).unwrap();
        assert_eq!(settings.value("theme".to_owned()).unwrap(), None);
    }

    #[test]
    fn history_controls_persist_and_clear() {
        use paperwarden_store::{HistoryOutcome, JobRecord};
        let dir = Dir::new();
        let settings = open_settings(dir.db()).unwrap();
        assert_eq!(
            settings.history_prefs().unwrap(),
            HistoryPrefs {
                enabled: true,
                file_names: true
            }
        );
        settings
            .lock()
            .unwrap()
            .store
            .record_job(&JobRecord {
                job_id: "job-1".to_owned(),
                operation: "pdf.view".to_owned(),
                outcome: HistoryOutcome::Exported,
                started_at: 1,
                finished_at: 2,
                display_name: Some("tax.pdf".to_owned()),
            })
            .unwrap();
        assert_eq!(settings.history_count().unwrap(), 1);
        settings.set_history_enabled(false).unwrap();
        settings.set_history_file_names(false).unwrap();
        drop(settings);

        let settings = open_settings(dir.db()).unwrap();
        assert_eq!(
            settings.history_prefs().unwrap(),
            HistoryPrefs {
                enabled: false,
                file_names: false
            }
        );
        // The history controls never travel in a backup.
        let text = String::from_utf8(settings.export_backup().unwrap()).unwrap();
        assert!(!text.contains("history."), "{text}");
        settings.clear_history().unwrap();
        assert_eq!(settings.history_count().unwrap(), 0);
    }

    #[test]
    fn database_errors_are_storage_errors_without_sqlite_text() {
        let dir = Dir::new();
        // A directory cannot be opened as a database.
        let error = open_settings(dir.0.to_string_lossy().into_owned()).unwrap_err();
        assert_eq!(error.kind, BridgeErrorKind::Storage);
    }

    #[test]
    fn keys_follow_the_stores_rules() {
        let dir = Dir::new();
        let settings = open_settings(dir.db()).unwrap();
        let error = settings
            .set_value("Not A Key".to_owned(), "x".to_owned())
            .unwrap_err();
        assert_eq!(error.kind, BridgeErrorKind::InvalidInput);
        assert_eq!(
            open_settings("relative.db".to_owned()).unwrap_err().kind,
            BridgeErrorKind::InvalidInput
        );
    }

    #[test]
    fn a_backup_is_previewed_then_applied_exactly() {
        let (from, to) = (Dir::new(), Dir::new());
        let source = open_settings(from.db()).unwrap();
        source
            .set_value("theme".to_owned(), "dark".to_owned())
            .unwrap();
        let bytes = source.export_backup().unwrap();

        let target = open_settings(to.db()).unwrap();
        target
            .set_value("theme".to_owned(), "light".to_owned())
            .unwrap();
        assert_eq!(
            target.apply_backup().unwrap_err().kind,
            BridgeErrorKind::InvalidInput,
            "nothing is applied without a preview"
        );
        let preview = target.preview_backup(bytes).unwrap();
        assert_eq!(preview.refusal, None);
        assert_eq!(
            preview.changes,
            [BackupChange {
                kind: BackupChangeKind::ChangeSetting,
                name: "theme".to_owned(),
                from: Some("light".to_owned()),
                to: Some("dark".to_owned())
            }]
        );
        assert_eq!(
            target.value("theme".to_owned()).unwrap().as_deref(),
            Some("light"),
            "previewing writes nothing"
        );
        assert_eq!(target.apply_backup().unwrap(), 1);
        assert_eq!(
            target.value("theme".to_owned()).unwrap().as_deref(),
            Some("dark")
        );
        assert_eq!(
            target.apply_backup().unwrap_err().kind,
            BridgeErrorKind::InvalidInput,
            "a preview is applied once"
        );
    }

    #[test]
    fn a_bad_file_is_a_refusal_and_clears_the_previous_preview() {
        let dir = Dir::new();
        let settings = open_settings(dir.db()).unwrap();
        let good = settings.export_backup().unwrap();
        settings.preview_backup(good).unwrap();
        let preview = settings.preview_backup(b"%PDF-1.7".to_vec()).unwrap();
        assert_eq!(preview.refusal, Some(BackupRefusal::NotABackup));
        assert!(preview.changes.is_empty());
        assert_eq!(
            settings.apply_backup().unwrap_err().kind,
            BridgeErrorKind::InvalidInput
        );
        let newer = br#"{"format":"paperwarden-backup","version":9,"settings":{},"workflows":[]}"#;
        assert_eq!(
            settings.preview_backup(newer.to_vec()).unwrap().refusal,
            Some(BackupRefusal::NewerVersion)
        );
    }
}
