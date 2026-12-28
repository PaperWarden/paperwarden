//! Moving settings and saved workflows to a new phone by hand (#64,
//! ADR-0006: automatic cloud backup stays off).
//!
//! [`Store::export_backup`] writes one versioned JSON file:
//!
//! ```json
//! {
//!   "format": "paperwarden-backup",
//!   "version": 1,
//!   "settings": { "theme": "dark" },
//!   "workflows": [ { "name": "Compress", "steps": [], "updated_at": 0 } ]
//! }
//! ```
//!
//! It holds settings and saved workflows only: never job history, the search
//! index or any document content. The search-index switch and the
//! job-history controls are left out too: they are privacy choices the user
//! makes again on the new device.
//!
//! Importing treats the file as hostile. [`parse_backup`] refuses:
//! - anything but this exact shape and version;
//! - a file over [`MAX_BACKUP_BYTES`];
//! - more than [`MAX_BACKUP_SETTINGS`] settings or [`MAX_BACKUP_WORKFLOWS`]
//!   workflows;
//! - any key, value, name or workflow the store's own rules refuse.
//!
//! [`Store::import_changes`] lists what would change, for the user to
//! confirm. [`Store::apply_backup`] then writes it in one transaction. An
//! import adds and replaces; it never deletes anything, and it never runs
//! anything: workflows are stored, not executed.

use std::collections::BTreeMap;
use std::fmt;

use rusqlite::params;
use serde_json::{Map, Value};

use crate::{check_key, check_workflow, Result, Store, StoreError, MAX_VALUE_BYTES};

/// The `format` field of every backup file.
pub const BACKUP_FORMAT: &str = "paperwarden-backup";
/// The format version this build writes and reads.
pub const BACKUP_VERSION: u64 = 1;
/// The largest backup file accepted, in bytes.
pub const MAX_BACKUP_BYTES: usize = 8 * 1024 * 1024;
/// The most settings a backup may hold.
pub const MAX_BACKUP_SETTINGS: usize = 256;
/// The most workflows a backup may hold.
pub const MAX_BACKUP_WORKFLOWS: usize = 100;

/// Settings that are never exported or imported: the search-index
/// switch, the job-history controls and remembering documents are privacy choices made on each device, and
/// hiding history file names also removes names already saved, which a
/// plain setting write would not.
const PRIVATE_KEYS: &[&str] = &[
    crate::INDEX_ENABLED_KEY,
    crate::HISTORY_ENABLED,
    crate::HISTORY_FILE_NAMES,
    crate::library::LIBRARY_ENABLED,
];

/// A backup's contents, checked.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct Backup {
    /// Settings, by key.
    pub settings: BTreeMap<String, String>,
    /// Workflows, by name: their steps as compact JSON, and when they were
    /// last changed (seconds since the Unix epoch).
    pub workflows: BTreeMap<String, (String, i64)>,
}

/// Why a backup file was refused. Every case leaves the store unchanged.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum BackupError {
    /// Larger than [`MAX_BACKUP_BYTES`].
    TooLarge,
    /// Not JSON, or JSON nested too deeply.
    NotJson,
    /// Not a PaperWarden backup: a wrong `format`, or a missing or unknown
    /// field.
    NotABackup,
    /// Written by a newer app version.
    NewerVersion,
    /// More settings or workflows than allowed.
    TooManyEntries,
    /// A setting or workflow breaks the store's rules.
    InvalidEntry(&'static str),
}

impl fmt::Display for BackupError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::TooLarge => f.write_str("the file is too large to be a backup"),
            Self::NotJson => f.write_str("the file is not a backup"),
            Self::NotABackup => f.write_str("the file is not a PaperWarden backup"),
            Self::NewerVersion => f.write_str("the backup is from a newer version of PaperWarden"),
            Self::TooManyEntries => f.write_str("the backup has too many entries"),
            Self::InvalidEntry(reason) => write!(f, "the backup has an invalid entry: {reason}"),
        }
    }
}

impl std::error::Error for BackupError {}

/// One change an import would make.
#[derive(Clone, Debug, Eq, PartialEq)]
pub enum Change {
    /// A setting that does not exist yet.
    AddSetting {
        /// Its key.
        key: String,
        /// Its value.
        value: String,
    },
    /// A setting whose value would change.
    ChangeSetting {
        /// Its key.
        key: String,
        /// The current value.
        from: String,
        /// The imported value.
        to: String,
    },
    /// A workflow that does not exist yet.
    AddWorkflow {
        /// Its name.
        name: String,
    },
    /// A workflow whose steps would be replaced.
    ReplaceWorkflow {
        /// Its name.
        name: String,
    },
}

/// Checks a backup file and returns its contents.
///
/// A key that appears twice in the settings object keeps its last value.
///
/// # Errors
///
/// A [`BackupError`] for anything but a well-formed backup of this version
/// within the limits.
pub fn parse_backup(bytes: &[u8]) -> std::result::Result<Backup, BackupError> {
    if bytes.len() > MAX_BACKUP_BYTES {
        return Err(BackupError::TooLarge);
    }
    // serde_json refuses nesting deeper than 128 levels, so a hostile file
    // cannot exhaust the stack.
    let value: Value = serde_json::from_slice(bytes).map_err(|_| BackupError::NotJson)?;
    let Value::Object(mut root) = value else {
        return Err(BackupError::NotABackup);
    };
    if root.get("format").and_then(Value::as_str) != Some(BACKUP_FORMAT) {
        return Err(BackupError::NotABackup);
    }
    match root.get("version").and_then(Value::as_u64) {
        Some(BACKUP_VERSION) => {}
        Some(version) if version > BACKUP_VERSION => return Err(BackupError::NewerVersion),
        _ => return Err(BackupError::NotABackup),
    }
    let (Some(Value::Object(settings)), Some(Value::Array(workflows))) =
        (root.remove("settings"), root.remove("workflows"))
    else {
        return Err(BackupError::NotABackup);
    };
    // Exactly these four fields: a file with more was meant for another
    // version or another program.
    if root.len() != 2 {
        return Err(BackupError::NotABackup);
    }
    if settings.len() > MAX_BACKUP_SETTINGS || workflows.len() > MAX_BACKUP_WORKFLOWS {
        return Err(BackupError::TooManyEntries);
    }
    let mut backup = Backup::default();
    for (key, value) in settings {
        let Value::String(value) = value else {
            return Err(BackupError::InvalidEntry("a setting's value is not text"));
        };
        check_setting(&key, &value)?;
        if PRIVATE_KEYS.contains(&key.as_str()) {
            return Err(BackupError::InvalidEntry(
                "a setting that is never imported",
            ));
        }
        backup.settings.insert(key, value);
    }
    for workflow in workflows {
        let (name, steps, updated_at) = workflow_entry(workflow)?;
        if backup.workflows.insert(name, (steps, updated_at)).is_some() {
            return Err(BackupError::InvalidEntry(
                "two workflows have the same name",
            ));
        }
    }
    Ok(backup)
}

fn check_setting(key: &str, value: &str) -> std::result::Result<(), BackupError> {
    check_key(key).map_err(|_| BackupError::InvalidEntry("a setting key is malformed"))?;
    if value.len() > MAX_VALUE_BYTES {
        return Err(BackupError::InvalidEntry("a setting value is too long"));
    }
    Ok(())
}

fn workflow_entry(value: Value) -> std::result::Result<(String, String, i64), BackupError> {
    let Value::Object(mut entry) = value else {
        return Err(BackupError::InvalidEntry("a workflow is not an object"));
    };
    let (Some(Value::String(name)), Some(steps), Some(updated_at)) = (
        entry.remove("name"),
        entry.remove("steps"),
        entry.remove("updated_at").as_ref().and_then(Value::as_i64),
    ) else {
        return Err(BackupError::InvalidEntry("a workflow is missing a field"));
    };
    if !entry.is_empty() {
        return Err(BackupError::InvalidEntry("a workflow has an unknown field"));
    }
    if updated_at < 0 {
        return Err(BackupError::InvalidEntry("a workflow's time is negative"));
    }
    // Compact, so the size rule applies to what is stored.
    let steps = serde_json::to_string(&steps)
        .map_err(|_| BackupError::InvalidEntry("a workflow's steps are not JSON"))?;
    check_workflow(&name, &steps).map_err(|error| match error {
        StoreError::Invalid(reason) => BackupError::InvalidEntry(reason),
        _ => BackupError::InvalidEntry("a workflow is invalid"),
    })?;
    Ok((name, steps, updated_at))
}

impl Store {
    /// Writes this device's settings and saved workflows as a backup file.
    /// Job history, the search index and the index switch are never
    /// included.
    ///
    /// # Errors
    ///
    /// A database error, or [`StoreError::Invalid`] if a stored workflow is
    /// not valid JSON.
    pub fn export_backup(&self) -> Result<Vec<u8>> {
        let mut settings = Map::new();
        let mut statement = self
            .connection
            .prepare("SELECT key, value FROM settings ORDER BY key")?;
        let rows = statement.query_map([], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })?;
        for row in rows {
            let (key, value) = row?;
            if !PRIVATE_KEYS.contains(&key.as_str()) {
                settings.insert(key, Value::String(value));
            }
        }
        let mut workflows = Vec::new();
        let mut statement = self
            .connection
            .prepare("SELECT name, steps, updated_at FROM workflows ORDER BY name")?;
        let rows = statement.query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, i64>(2)?,
            ))
        })?;
        for row in rows {
            let (name, steps, updated_at) = row?;
            let steps: Value = serde_json::from_str(&steps)
                .map_err(|_| StoreError::Invalid("a stored workflow is not valid JSON"))?;
            let mut entry = Map::new();
            entry.insert("name".to_owned(), Value::String(name));
            entry.insert("steps".to_owned(), steps);
            entry.insert("updated_at".to_owned(), Value::from(updated_at));
            workflows.push(Value::Object(entry));
        }
        let mut root = Map::new();
        root.insert("format".to_owned(), Value::from(BACKUP_FORMAT));
        root.insert("version".to_owned(), Value::from(BACKUP_VERSION));
        root.insert("settings".to_owned(), Value::Object(settings));
        root.insert("workflows".to_owned(), Value::Array(workflows));
        serde_json::to_vec_pretty(&Value::Object(root))
            .map_err(|_| StoreError::Invalid("the backup could not be written"))
    }

    /// What importing `backup` would change, settings first, each sorted.
    /// Entries already equal to the backup's are left out.
    ///
    /// # Errors
    ///
    /// A database error.
    pub fn import_changes(&self, backup: &Backup) -> Result<Vec<Change>> {
        let mut changes = Vec::new();
        for (key, value) in &backup.settings {
            match self.setting(key)? {
                None => changes.push(Change::AddSetting {
                    key: key.clone(),
                    value: value.clone(),
                }),
                Some(current) if current != *value => changes.push(Change::ChangeSetting {
                    key: key.clone(),
                    from: current,
                    to: value.clone(),
                }),
                Some(_) => {}
            }
        }
        for (name, (steps, _)) in &backup.workflows {
            match self.workflow(name)? {
                None => changes.push(Change::AddWorkflow { name: name.clone() }),
                Some(current) if !same_json(&current, steps) => {
                    changes.push(Change::ReplaceWorkflow { name: name.clone() });
                }
                Some(_) => {}
            }
        }
        Ok(changes)
    }

    /// Writes `backup` in one transaction: either every entry is stored or
    /// none is. Returns how many entries changed.
    ///
    /// # Errors
    ///
    /// [`StoreError::Invalid`] if an entry breaks the store's rules (a
    /// [`Backup`] from [`parse_backup`] never does), or a database error.
    pub fn apply_backup(&mut self, backup: &Backup) -> Result<usize> {
        let changed = self.import_changes(backup)?.len();
        let transaction = self.connection.transaction()?;
        for (key, value) in &backup.settings {
            check_key(key)?;
            if value.len() > MAX_VALUE_BYTES || PRIVATE_KEYS.contains(&key.as_str()) {
                return Err(StoreError::Invalid("a setting may not be imported"));
            }
            transaction.execute(
                "INSERT INTO settings (key, value) VALUES (?1, ?2)
                 ON CONFLICT (key) DO UPDATE SET value = excluded.value",
                params![key, value],
            )?;
        }
        for (name, (steps, updated_at)) in &backup.workflows {
            check_workflow(name, steps)?;
            let valid: bool =
                transaction.query_row("SELECT json_valid(?1)", [steps], |row| row.get(0))?;
            if !valid {
                return Err(StoreError::Invalid("workflow steps are not valid JSON"));
            }
            transaction.execute(
                "INSERT INTO workflows (name, steps, updated_at) VALUES (?1, ?2, ?3)
                 ON CONFLICT (name) DO UPDATE SET steps = excluded.steps, updated_at = excluded.updated_at",
                params![name, steps, updated_at],
            )?;
        }
        transaction.commit()?;
        Ok(changed)
    }
}

/// Whether two JSON texts hold the same value.
fn same_json(a: &str, b: &str) -> bool {
    match (
        serde_json::from_str::<Value>(a),
        serde_json::from_str::<Value>(b),
    ) {
        (Ok(a), Ok(b)) => a == b,
        _ => false,
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::indexing_slicing)]
mod tests {
    use super::*;

    fn populated() -> Store {
        let mut store = Store::open_in_memory().unwrap();
        store.set_setting("theme", "dark").unwrap();
        store.set_setting("ocr.language", "eng").unwrap();
        store.enable_index().unwrap();
        store
            .save_workflow("Compress", r#"[{"op":"pdf.rewrite"}]"#, 1_700_000_000)
            .unwrap();
        store
            .save_workflow(
                "Merge then lock",
                r#"[{"op":"pdf.merge"},{"op":"pdf.encrypt"}]"#,
                1_700_000_100,
            )
            .unwrap();
        store
            .index_document("doc-1", "Tax return", "private words")
            .unwrap();
        store
            .record_job(&crate::JobRecord {
                job_id: "job-1".to_owned(),
                operation: "pdf.merge".to_owned(),
                outcome: crate::HistoryOutcome::Exported,
                started_at: 1,
                finished_at: 2,
                display_name: Some("Bank statement.pdf".to_owned()),
            })
            .unwrap();
        store
    }

    #[test]
    fn a_backup_round_trips_settings_and_workflows_only() {
        let source = populated();
        let bytes = source.export_backup().unwrap();
        let text = String::from_utf8(bytes.clone()).unwrap();
        for private in [
            "private words",
            "Tax return",
            "doc-1",
            "Bank statement",
            "job-1",
            "index.enabled",
        ] {
            assert!(!text.contains(private), "the backup leaks {private:?}");
        }

        let backup = parse_backup(&bytes).unwrap();
        let mut target = Store::open_in_memory().unwrap();
        let changes = target.import_changes(&backup).unwrap();
        assert_eq!(changes.len(), 4, "{changes:?}");
        assert_eq!(target.apply_backup(&backup).unwrap(), 4);

        assert_eq!(target.setting("theme").unwrap().as_deref(), Some("dark"));
        assert_eq!(
            target.setting("ocr.language").unwrap().as_deref(),
            Some("eng")
        );
        assert_eq!(
            target.workflow_names().unwrap(),
            ["Compress", "Merge then lock"]
        );
        assert!(same_json(
            &target.workflow("Compress").unwrap().unwrap(),
            r#"[{"op":"pdf.rewrite"}]"#
        ));
        assert!(
            !target.index_enabled().unwrap(),
            "indexing stays a fresh opt-in"
        );
        assert!(target.recent_jobs(10).unwrap().is_empty());
        // Importing the same file again changes nothing.
        assert!(target.import_changes(&backup).unwrap().is_empty());
        assert_eq!(target.export_backup().unwrap(), bytes);
    }

    #[test]
    fn the_preview_shows_what_changes_and_nothing_is_deleted() {
        let mut target = Store::open_in_memory().unwrap();
        target.set_setting("theme", "light").unwrap();
        target.set_setting("kept", "yes").unwrap();
        target.save_workflow("Compress", "[]", 1).unwrap();
        target.save_workflow("Mine", "[1]", 1).unwrap();

        let backup = parse_backup(&populated().export_backup().unwrap()).unwrap();
        let changes = target.import_changes(&backup).unwrap();
        assert_eq!(
            changes,
            [
                Change::AddSetting {
                    key: "ocr.language".to_owned(),
                    value: "eng".to_owned()
                },
                Change::ChangeSetting {
                    key: "theme".to_owned(),
                    from: "light".to_owned(),
                    to: "dark".to_owned()
                },
                Change::ReplaceWorkflow {
                    name: "Compress".to_owned()
                },
                Change::AddWorkflow {
                    name: "Merge then lock".to_owned()
                },
            ]
        );
        target.apply_backup(&backup).unwrap();
        assert_eq!(target.setting("kept").unwrap().as_deref(), Some("yes"));
        assert!(target.workflow("Mine").unwrap().is_some());
    }

    fn refused(json: &str) -> BackupError {
        parse_backup(json.as_bytes()).unwrap_err()
    }

    const HEADER: &str = r#""format":"paperwarden-backup","version":1"#;

    #[test]
    fn anything_but_a_backup_is_refused() {
        assert_eq!(refused(""), BackupError::NotJson);
        assert_eq!(refused("%PDF-1.7"), BackupError::NotJson);
        assert_eq!(refused("[]"), BackupError::NotABackup);
        assert_eq!(
            refused(r#"{"format":"other","version":1,"settings":{},"workflows":[]}"#),
            BackupError::NotABackup
        );
        assert_eq!(
            refused(&format!(r#"{{{HEADER},"settings":{{}}}}"#)),
            BackupError::NotABackup
        );
        assert_eq!(
            refused(&format!(
                r#"{{{HEADER},"settings":{{}},"workflows":[],"extra":1}}"#
            )),
            BackupError::NotABackup
        );
        assert_eq!(
            refused(r#"{"format":"paperwarden-backup","version":2,"settings":{},"workflows":[]}"#),
            BackupError::NewerVersion
        );
        assert_eq!(
            refused(r#"{"format":"paperwarden-backup","version":0,"settings":{},"workflows":[]}"#),
            BackupError::NotABackup
        );
        assert!(
            parse_backup(format!(r#"{{{HEADER},"settings":{{}},"workflows":[]}}"#).as_bytes())
                .is_ok()
        );
    }

    #[test]
    fn entries_follow_the_stores_rules() {
        let setting = |key: &str, value: &str| {
            refused(&format!(
                r#"{{{HEADER},"settings":{{{}:{}}},"workflows":[]}}"#,
                serde_json::to_string(key).unwrap(),
                serde_json::to_string(value).unwrap()
            ))
        };
        assert!(matches!(
            setting("Theme", "dark"),
            BackupError::InvalidEntry(_)
        ));
        assert!(matches!(
            setting("../etc", "x"),
            BackupError::InvalidEntry(_)
        ));
        assert!(matches!(
            setting("theme", &"x".repeat(MAX_VALUE_BYTES + 1)),
            BackupError::InvalidEntry(_)
        ));
        assert!(matches!(
            setting("index.enabled", "1"),
            BackupError::InvalidEntry(_)
        ));
        for private in ["history.enabled", "history.file-names"] {
            assert!(matches!(
                setting(private, "1"),
                BackupError::InvalidEntry(_)
            ));
        }
        assert!(matches!(
            refused(&format!(
                r#"{{{HEADER},"settings":{{"theme":1}},"workflows":[]}}"#
            )),
            BackupError::InvalidEntry(_)
        ));

        let workflow = |entry: &str| {
            refused(&format!(
                r#"{{{HEADER},"settings":{{}},"workflows":[{entry}]}}"#
            ))
        };
        for entry in [
            r#"{"name":"","steps":[],"updated_at":0}"#,
            r#"{"name":"a\u0000b","steps":[],"updated_at":0}"#,
            r#"{"name":"x","steps":[],"updated_at":-1}"#,
            r#"{"name":"x","steps":[]}"#,
            r#"{"name":"x","steps":[],"updated_at":0,"run":true}"#,
            r#"{"name":"x","steps":[],"updated_at":0},{"name":"x","steps":[],"updated_at":0}"#,
            "7",
        ] {
            assert!(
                matches!(workflow(entry), BackupError::InvalidEntry(_)),
                "{entry}"
            );
        }
        let big = format!(
            r#"{{"name":"big","steps":{},"updated_at":0}}"#,
            serde_json::to_string(&"x".repeat(crate::MAX_WORKFLOW_BYTES)).unwrap()
        );
        assert!(matches!(workflow(&big), BackupError::InvalidEntry(_)));
    }

    #[test]
    fn limits_are_enforced_before_anything_is_stored() {
        let many: Vec<String> = (0..=MAX_BACKUP_SETTINGS)
            .map(|i| format!(r#""k{i}":"v""#))
            .collect();
        assert_eq!(
            refused(&format!(
                r#"{{{HEADER},"settings":{{{}}},"workflows":[]}}"#,
                many.join(",")
            )),
            BackupError::TooManyEntries
        );
        assert_eq!(
            parse_backup(&vec![b' '; MAX_BACKUP_BYTES + 1]).unwrap_err(),
            BackupError::TooLarge
        );
        // Deep nesting is refused by the parser, not by the stack.
        let deep = format!("{}{}", "[".repeat(100_000), "]".repeat(100_000));
        assert_eq!(refused(&deep), BackupError::NotJson);
    }

    #[test]
    fn unusual_but_valid_entries_round_trip() {
        // A NUL and an emoji in a value (as JSON escapes), a repeated key,
        // non-ASCII names, and numbers of every JSON form.
        let settings = r#""note":"a\u0000b 😀","theme":"x","theme":"y""#;
        let workflow = r#"{"name":"Ünïcode ✓","steps":{"n":[2.5e3,-0,1e-7,null,true]},"updated_at":9007199254740993}"#;
        let json = format!(r#"{{{HEADER},"settings":{{{settings}}},"workflows":[{workflow}]}}"#);
        let backup = parse_backup(json.as_bytes()).unwrap();
        assert_eq!(backup.settings["theme"], "y", "the last repeated key wins");
        assert!(backup.settings["note"].contains('\0'));
        let mut store = Store::open_in_memory().unwrap();
        store.apply_backup(&backup).unwrap();
        let again = parse_backup(&store.export_backup().unwrap()).unwrap();
        assert_eq!(again, backup);
        assert!(store.import_changes(&again).unwrap().is_empty());
    }

    #[test]
    fn numbers_survive_a_round_trip_exactly() {
        // The backup_parse fuzz target found a number drifting on each round
        // trip without exact float parsing; these drift the same way (6e274
        // becomes 5.999999999999999e274, then 5.999999999999998e274).
        for number in [
            "6e274",
            "9806255173e-226",
            "710327946479e219",
            "2.5514999999999997e+111",
            "2.5515e+111",
            "0.1",
            "1e-300",
            "1.7976931348623157e308",
            "-0.0",
        ] {
            let json = format!(
                r#"{{{HEADER},"settings":{{}},"workflows":[{{"name":"n","steps":[{number}],"updated_at":0}}]}}"#
            );
            let backup = parse_backup(json.as_bytes()).unwrap();
            let mut store = Store::open_in_memory().unwrap();
            store.apply_backup(&backup).unwrap();
            let again = parse_backup(&store.export_backup().unwrap()).unwrap();
            assert_eq!(again, backup, "{number}");
        }
    }

    #[test]
    fn a_failed_apply_leaves_nothing_behind() {
        let mut target = Store::open_in_memory().unwrap();
        let mut backup = Backup::default();
        backup
            .settings
            .insert("theme".to_owned(), "dark".to_owned());
        // Not from parse_backup: an entry the store refuses, after a good one.
        backup
            .workflows
            .insert("bad".to_owned(), ("{not json".to_owned(), 0));
        assert!(target.apply_backup(&backup).is_err());
        assert_eq!(target.setting("theme").unwrap(), None);
    }
}
