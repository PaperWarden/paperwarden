# Privacy

PaperWarden is designed so that core document work does not require trust in a
PaperWarden-operated service.

## Commitments

- Documents and derived content are processed locally.
- There are no accounts, ads, analytics, telemetry, or hosted processing services.
- Originals are preserved unless the user explicitly chooses to replace or delete
  a file through the operating system.
- Temporary workspaces are isolated and removed after every terminal job state.
- Local indexing is opt-in and can be cleared. The index stores search terms,
  never document text, and clearing it removes them from the database files.
- Job history stays on the device. In Settings it can be turned off, kept
  without file names (which also removes names already saved), or cleared at
  any time; clearing removes it from the database files.
- The list in Files holds references to PDFs you opened or made: the name, where
  the file is, its folder in the list and when it was last used, never a copy.
  It is off until you turn it on in Settings; turning it off again forgets
  every entry.
- App Lock keeps a salted hash of the PIN, never the PIN. A fingerprint or face
  is checked by the system; PaperWarden learns only whether it matched.
- App data (settings, job history, the list of files, the index) is excluded from cloud backup and
  device-to-device transfer.
- Sanitization exports a new copy and provides a before/after report.

## Diagnostics

PaperWarden does not automatically upload crash reports or logs. Any future
user-initiated diagnostic export must be reviewed as a new privacy surface.

## Scope changes

Any proposal involving network access, remote processing, accounts, analytics, or
diagnostic upload requires a public ADR and an explicit update to the product
invariants before implementation.

