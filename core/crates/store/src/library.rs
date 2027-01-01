//! The documents PaperWarden remembers (ADR-0009): references only.
//!
//! An entry is the address the system's file picker gave, the file's name,
//! where it came from, the folder the user put it in and when it was last
//! used. The document itself is never copied here. The platform holds a
//! read permission for each address; every call that drops entries returns
//! their addresses, so that the platform can give the permissions back.

use rusqlite::{params, OptionalExtension, Row};

use crate::{Result, Store, StoreError};

/// Most documents remembered. The oldest outside any folder go first.
/// Android keeps 128 permissions for one app on older versions.
pub const MAX_DOCUMENTS: usize = 100;
/// Most documents in folders, so there is always room for recent ones.
pub const MAX_IN_FOLDERS: usize = 80;
/// Longest address, in bytes.
pub const MAX_ADDRESS_BYTES: usize = 4096;
/// Longest document or folder name, in characters.
pub const MAX_NAME_CHARS: usize = 120;

pub(crate) const LIBRARY_ENABLED: &str = "library.enabled";

/// How a document came to be remembered.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum DocumentSource {
    /// The user opened it.
    Opened,
    /// A PaperWarden tool made it and the user saved it.
    Made,
    /// The scanner made it and the user saved it.
    Scanned,
    /// "Put on guard" made it, a protected copy, and the user saved it.
    Guarded,
}

impl DocumentSource {
    fn as_str(self) -> &'static str {
        match self {
            Self::Opened => "opened",
            Self::Made => "made",
            Self::Scanned => "scanned",
            Self::Guarded => "guarded",
        }
    }

    fn parse(value: &str) -> Self {
        match value {
            "made" => Self::Made,
            "scanned" => Self::Scanned,
            "guarded" => Self::Guarded,
            _ => Self::Opened,
        }
    }
}

/// What "Put on guard" did to a copy.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct Protection {
    /// How many places were blacked out.
    pub blacked_out: u32,
    /// Whether its hidden details were removed.
    pub cleaned: bool,
    /// Whether it asks for a password.
    pub locked: bool,
}

/// A remembered document.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Document {
    /// Its number, never used again for another.
    pub id: i64,
    /// Where the platform finds it.
    pub address: String,
    /// Its name, for display.
    pub name: String,
    /// How it came here.
    pub source: DocumentSource,
    /// The folder the user put it in.
    pub folder: Option<String>,
    /// When it was last used, seconds since the Unix epoch.
    pub used_at: i64,
    /// What was done to it, if it is guarded.
    pub protection: Protection,
}

fn document(row: &Row<'_>) -> rusqlite::Result<Document> {
    let source: String = row.get(3)?;
    Ok(Document {
        id: row.get(0)?,
        address: row.get(1)?,
        name: row.get(2)?,
        source: DocumentSource::parse(&source),
        folder: row.get(4)?,
        used_at: row.get(5)?,
        protection: Protection {
            blacked_out: row.get(6)?,
            cleaned: row.get(7)?,
            locked: row.get(8)?,
        },
    })
}

/// `name` fit to keep: no control or direction-changing characters, no
/// spaces around it, and at most [`MAX_NAME_CHARS`].
fn clean(name: &str) -> String {
    let kept: String = name
        .chars()
        .filter(|c| {
            !c.is_control()
                && !matches!(c, '\u{200E}' | '\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}')
        })
        .take(MAX_NAME_CHARS)
        .collect();
    kept.trim().to_owned()
}

impl Store {
    /// Whether documents are remembered. Off until the user turns it on.
    ///
    /// # Errors
    ///
    /// Returns a database error.
    pub fn library_enabled(&self) -> Result<bool> {
        // Not `flag`, which counts a missing setting as on.
        Ok(self.setting(LIBRARY_ENABLED)?.as_deref() == Some("on"))
    }

    /// Versions that remembered files by default stored no choice. Where they
    /// left documents, remembering was on, and stays on: a list that is shown
    /// while the setting says off would be a lie.
    pub(crate) fn keep_library_choice(&self) -> Result<()> {
        self.connection.execute(
            "INSERT INTO settings (key, value)
             SELECT ?1, 'on' WHERE EXISTS (SELECT 1 FROM documents)
             ON CONFLICT (key) DO NOTHING",
            [LIBRARY_ENABLED],
        )?;
        Ok(())
    }

    /// Turns remembering on or off. Turning it off forgets every document,
    /// and returns their addresses.
    ///
    /// # Errors
    ///
    /// Returns a database error.
    pub fn set_library_enabled(&mut self, enabled: bool) -> Result<Vec<String>> {
        self.set_flag(LIBRARY_ENABLED, enabled)?;
        if enabled {
            Ok(Vec::new())
        } else {
            self.clear_documents()
        }
    }

    /// Remembers a document, or that a known one was used again; its folder
    /// and source then stay. Only a file saved over a known one can make it
    /// guarded, or no longer guarded. Returns the addresses no longer remembered:
    /// `address` itself if remembering is off.
    ///
    /// # Errors
    ///
    /// Returns [`StoreError::Invalid`] for an empty or too long address, or
    /// a database error.
    pub fn remember_document(
        &mut self,
        address: &str,
        name: &str,
        source: DocumentSource,
        now: i64,
    ) -> Result<Vec<String>> {
        if address.is_empty() || address.len() > MAX_ADDRESS_BYTES {
            return Err(StoreError::Invalid(
                "a document address is empty or too long",
            ));
        }
        if !self.library_enabled()? {
            return Ok(vec![address.to_owned()]);
        }
        let mut name = clean(name);
        if name.is_empty() {
            "Document".clone_into(&mut name);
        }
        let transaction = self.connection.transaction()?;
        transaction.execute(
            "INSERT INTO documents (address, name, source, used_at) VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT (address) DO UPDATE SET
                 name = excluded.name,
                 used_at = excluded.used_at,
                 source = CASE
                     WHEN excluded.source <> 'opened'
                          AND 'guarded' IN (source, excluded.source)
                     THEN excluded.source
                     ELSE source
                 END,
                 blacked_out = CASE excluded.source WHEN 'opened' THEN blacked_out ELSE 0 END,
                 cleaned = CASE excluded.source WHEN 'opened' THEN cleaned ELSE 0 END,
                 locked = CASE excluded.source WHEN 'opened' THEN locked ELSE 0 END",
            params![address, name, source.as_str(), now],
        )?;
        let dropped = {
            let mut statement = transaction.prepare(
                "DELETE FROM documents WHERE id IN (
                     SELECT id FROM documents
                     ORDER BY folder IS NULL, used_at DESC, id DESC
                     LIMIT -1 OFFSET ?1)
                 RETURNING address",
            )?;
            let limit = i64::try_from(MAX_DOCUMENTS).unwrap_or(i64::MAX);
            let rows = statement.query_map([limit], |row| row.get(0))?;
            rows.collect::<rusqlite::Result<_>>()?
        };
        transaction.commit()?;
        Ok(dropped)
    }

    /// Notes what was done to the guarded copy at `address`. Does nothing if
    /// it is not remembered, or not guarded.
    ///
    /// # Errors
    ///
    /// Returns a database error.
    pub fn note_protection(&mut self, address: &str, protection: Protection) -> Result<()> {
        self.connection.execute(
            "UPDATE documents SET blacked_out = ?2, cleaned = ?3, locked = ?4
             WHERE address = ?1 AND source = 'guarded'",
            params![
                address,
                protection.blacked_out,
                protection.cleaned,
                protection.locked
            ],
        )?;
        Ok(())
    }

    /// Every remembered document, last used first.
    ///
    /// # Errors
    ///
    /// Returns a database error.
    pub fn documents(&self) -> Result<Vec<Document>> {
        let mut statement = self.connection.prepare(
            "SELECT id, address, name, source, folder, used_at, blacked_out, cleaned, locked
             FROM documents
             ORDER BY used_at DESC, id DESC",
        )?;
        let rows = statement.query_map([], document)?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    /// Puts a document in `folder`, or takes it out with `None`. A folder
    /// exists while something is in it. A folder that differs only in case
    /// is the same one, under the name it has.
    ///
    /// # Errors
    ///
    /// Returns [`StoreError::Invalid`] for an empty name or when folders
    /// hold [`MAX_IN_FOLDERS`] documents, or a database error.
    pub fn move_document(&mut self, id: i64, folder: Option<&str>) -> Result<()> {
        let folder = folder.map(clean);
        if folder.as_ref().is_some_and(String::is_empty) {
            return Err(StoreError::Invalid("a folder needs a name"));
        }
        let folder = match folder {
            None => None,
            Some(name) => {
                let others: i64 = self.connection.query_row(
                    "SELECT count(*) FROM documents WHERE folder IS NOT NULL AND id <> ?1",
                    [id],
                    |row| row.get(0),
                )?;
                if usize::try_from(others).unwrap_or(usize::MAX) >= MAX_IN_FOLDERS {
                    return Err(StoreError::Invalid("folders are full"));
                }
                let lower = name.to_lowercase();
                let known = self
                    .documents()?
                    .into_iter()
                    .filter_map(|document| document.folder)
                    .find(|known| known.to_lowercase() == lower);
                Some(known.unwrap_or(name))
            }
        };
        self.connection.execute(
            "UPDATE documents SET folder = ?2 WHERE id = ?1",
            params![id, folder],
        )?;
        Ok(())
    }

    /// Forgets a document and returns its address, if it was remembered.
    ///
    /// # Errors
    ///
    /// Returns a database error.
    pub fn forget_document(&mut self, id: i64) -> Result<Option<String>> {
        let address = self
            .connection
            .query_row(
                "DELETE FROM documents WHERE id = ?1 RETURNING address",
                [id],
                |row| row.get(0),
            )
            .optional()?;
        self.purge()?;
        Ok(address)
    }

    /// Forgets every document, purges them from the database files and
    /// returns their addresses.
    ///
    /// # Errors
    ///
    /// Returns a database error.
    pub fn clear_documents(&mut self) -> Result<Vec<String>> {
        let addresses = {
            let mut statement = self
                .connection
                .prepare("DELETE FROM documents RETURNING address")?;
            let rows = statement.query_map([], |row| row.get(0))?;
            rows.collect::<rusqlite::Result<_>>()?
        };
        self.purge()?;
        Ok(addresses)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use DocumentSource::{Guarded, Made, Opened, Scanned};

    /// A store whose user has turned remembering on.
    fn store() -> Store {
        let mut store = Store::open_in_memory().expect("open");
        store.set_library_enabled(true).unwrap();
        store
    }

    fn names(store: &Store) -> Vec<String> {
        store
            .documents()
            .unwrap()
            .into_iter()
            .map(|document| document.name)
            .collect()
    }

    #[test]
    fn documents_are_listed_last_used_first_and_once() {
        let mut store = store();
        store.remember_document("a", "A.pdf", Opened, 1).unwrap();
        store.remember_document("b", "B.pdf", Scanned, 2).unwrap();
        assert_eq!(names(&store), ["B.pdf", "A.pdf"]);

        let id = store.documents().unwrap()[1].id;
        store.move_document(id, Some("Work")).unwrap();
        // Opened again, under a new name: the same entry, still in Work.
        store.remember_document("a", "A2.pdf", Made, 3).unwrap();
        let first = &store.documents().unwrap()[0];
        assert_eq!((first.id, first.name.as_str()), (id, "A2.pdf"));
        assert_eq!(
            (first.source, first.folder.as_deref()),
            (Opened, Some("Work"))
        );
    }

    #[test]
    fn guarded_follows_what_was_saved_last() {
        let mut store = store();
        let source = |store: &Store| store.documents().unwrap()[0].source;
        store.remember_document("a", "A.pdf", Made, 1).unwrap();
        store.remember_document("a", "A.pdf", Guarded, 2).unwrap();
        assert_eq!(source(&store), Guarded);
        // Opening it says nothing new about it.
        store.remember_document("a", "A.pdf", Opened, 3).unwrap();
        assert_eq!(source(&store), Guarded);
        // An unprotected file saved over it is not on guard.
        store.remember_document("a", "A.pdf", Made, 4).unwrap();
        assert_eq!(source(&store), Made);
    }

    #[test]
    fn what_was_done_stays_with_the_guarded_copy() {
        let done = Protection {
            blacked_out: 2,
            cleaned: true,
            locked: true,
        };
        let mut store = store();
        let noted = |store: &Store| store.documents().unwrap()[0].protection;
        store.remember_document("a", "A.pdf", Made, 1).unwrap();
        store.note_protection("a", done).unwrap();
        assert_eq!(noted(&store), Protection::default());
        store.remember_document("a", "A.pdf", Guarded, 2).unwrap();
        store.note_protection("a", done).unwrap();
        store.remember_document("a", "A.pdf", Opened, 3).unwrap();
        assert_eq!(noted(&store), done);
        // Another file saved over it says nothing about the new one.
        store.remember_document("a", "A.pdf", Guarded, 4).unwrap();
        assert_eq!(noted(&store), Protection::default());
    }

    #[test]
    fn the_oldest_outside_folders_are_dropped_and_returned() {
        let mut store = store();
        for n in 0..MAX_DOCUMENTS {
            let now = i64::try_from(n).unwrap();
            let dropped = store.remember_document(&format!("d{n}"), "D", Opened, now);
            assert!(dropped.unwrap().is_empty());
        }
        let oldest = store.documents().unwrap().pop().unwrap();
        store.move_document(oldest.id, Some("Keep")).unwrap();
        let dropped = store.remember_document("new", "N", Opened, 1000).unwrap();
        assert_eq!(dropped, ["d1"]);
        assert_eq!(store.documents().unwrap().len(), MAX_DOCUMENTS);
    }

    #[test]
    fn folders_have_a_name_a_limit_and_one_spelling() {
        let mut store = store();
        for n in 0..=MAX_IN_FOLDERS {
            store
                .remember_document(&format!("d{n}"), "D", Opened, 0)
                .unwrap();
        }
        let ids: Vec<i64> = store.documents().unwrap().iter().map(|d| d.id).collect();
        assert!(store.move_document(ids[0], Some(" \u{202E} ")).is_err());
        store.move_document(ids[0], Some("Work")).unwrap();
        for id in &ids[1..MAX_IN_FOLDERS] {
            store.move_document(*id, Some("work")).unwrap();
        }
        let folders: Vec<_> = store
            .documents()
            .unwrap()
            .into_iter()
            .filter_map(|d| d.folder)
            .collect();
        assert_eq!(folders.len(), MAX_IN_FOLDERS);
        assert!(folders.iter().all(|folder| folder == "Work"));
        assert!(store
            .move_document(ids[MAX_IN_FOLDERS], Some("Work"))
            .is_err());
        // Taking one out makes room, and moving within folders always works.
        store.move_document(ids[1], Some("Home")).unwrap();
        store.move_document(ids[0], None).unwrap();
        store
            .move_document(ids[MAX_IN_FOLDERS], Some("Work"))
            .unwrap();
    }

    #[test]
    fn a_new_install_remembers_nothing_until_it_is_turned_on() {
        let mut store = Store::open_in_memory().unwrap();
        assert!(!store.library_enabled().unwrap());
        // The address comes back, so that its permission is given back.
        assert_eq!(store.remember_document("a", "A", Opened, 1).unwrap(), ["a"]);
        assert!(store.documents().unwrap().is_empty());
        // The job history keeps its own default.
        assert!(store.history_settings().unwrap().enabled);

        store.set_library_enabled(true).unwrap();
        assert!(store.library_enabled().unwrap());
        assert!(store
            .remember_document("a", "A", Opened, 1)
            .unwrap()
            .is_empty());
        assert_eq!(names(&store), ["A"]);
    }

    #[test]
    fn a_choice_already_made_is_kept() {
        // As stored by versions that remembered files by default.
        for (stored, enabled) in [("on", true), ("off", false)] {
            let store = Store::open_in_memory().unwrap();
            store.set_setting("library.enabled", stored).unwrap();
            assert_eq!(store.library_enabled().unwrap(), enabled);
        }
    }

    #[test]
    fn documents_without_a_stored_choice_mean_it_was_on() {
        let mut store = store();
        store.remember_document("a", "A", Opened, 1).unwrap();
        store.remove_setting(LIBRARY_ENABLED).unwrap();
        // As when the app starts.
        store.keep_library_choice().unwrap();
        assert!(store.library_enabled().unwrap());
        assert_eq!(names(&store), ["A"]);

        // Turned off by the user, it stays off.
        store.set_library_enabled(false).unwrap();
        store.keep_library_choice().unwrap();
        assert!(!store.library_enabled().unwrap());
        assert!(store.documents().unwrap().is_empty());
    }

    #[test]
    fn turned_off_it_remembers_nothing_and_forgets_all() {
        let mut store = store();
        store.remember_document("a", "A", Opened, 1).unwrap();
        assert_eq!(store.set_library_enabled(false).unwrap(), ["a"]);
        assert!(store.documents().unwrap().is_empty());
        assert_eq!(store.remember_document("b", "B", Opened, 2).unwrap(), ["b"]);
        assert!(store.documents().unwrap().is_empty());
        assert!(store.set_library_enabled(true).unwrap().is_empty());
        assert!(store
            .remember_document("b", "B", Opened, 2)
            .unwrap()
            .is_empty());
        let id = store.documents().unwrap()[0].id;
        assert_eq!(store.forget_document(id).unwrap().as_deref(), Some("b"));
        assert_eq!(store.forget_document(id).unwrap(), None);
    }

    #[test]
    fn names_are_cleaned_and_nothing_is_backed_up() {
        let mut store = store();
        store
            .remember_document("a", " x\u{202E}fdp.exe\n", Opened, 1)
            .unwrap();
        store.remember_document("b", "\u{7}", Opened, 2).unwrap();
        assert_eq!(names(&store), ["Document", "xfdp.exe"]);
        assert!(store.remember_document("", "A", Opened, 1).is_err());
        let backup = String::from_utf8(store.export_backup().unwrap()).unwrap();
        assert!(
            !backup.contains("fdp") && !backup.contains("library"),
            "{backup}"
        );
    }
}
