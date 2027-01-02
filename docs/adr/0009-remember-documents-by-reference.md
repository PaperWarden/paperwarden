# ADR-0009: Remember documents by reference

**Status:** Accepted  
**Date:** 2026-12-23  
**Deciders:** PaperWarden maintainers  
**Amended:** 2027-01-01, for the uniform interface: papers on guard, first
pages in the list, and the names of the screens

## Context

The Files and Home screens have sections for folders and recent documents, but
nothing filled them. Every PDF had to be found in the system picker each time.

PaperWarden opens a PDF through a private copy that is deleted when the viewer
closes (#89), and holds no storage permission. A list of documents therefore
needs either lasting copies or lasting access to the originals.

- **Copies** would double the storage used and leave a second copy of a
  sensitive document that the user does not know to delete.
- **Access to all files** (`MANAGE_EXTERNAL_STORAGE`) is far more than a list
  needs.
- **Persisted grants:** Android's Storage Access Framework can keep the read
  grant for one document that the user already picked. The app can give it
  back, and Android lets the user take it away.

## Decision

Remember references, never copies.

- **What is kept:** the document's address (`content://` URI), name, source
  (opened, made here, scanned, on guard), folder and time of last use, in the
  local database (migration 4). No content, thumbnail, size or page count.
- **On guard:** for a copy made with Put on guard, also how many places were
  blacked out, whether hidden details were removed and whether it has a
  password (migration 5), so that "What was done" can say so later. Never what
  was blacked out, and never the password.
- **First pages:** lists show page 1 of each document. It is drawn from the
  file each time the app runs, one document at a time, through the same
  size-limited private copy as opening it, which is deleted at once. The pixels
  stay in memory, for at most 60 documents, and are never written. The
  pages of a document on guard are never shown: it has a blank page in a
  jacket. Only when it is the one used last is it read, for its size and
  number of pages.
- **What is remembered:** PDFs the user opens in the viewer or saves from a
  tool. A PDF picked as a tool's input is not.
- **Access:** a persisted grant for reading only, taken by `KeptFiles.kt` right
  after the user picked or saved the file. A provider that offers no lasting
  access means the document is not remembered.
- **Opening again** makes a private copy with the same limit and checks as a
  picked file. Kotlin copies only from an address the system lists among the
  app's persisted grants, whatever Dart asks for.
- **Limits:** 100 documents, of which at most 80 in folders. The oldest outside
  folders go first. Dropping an entry gives its grant back.
- **Folders** are labels in PaperWarden. They do not move files on the device.
- **Control:** off by default, unlike the job history: the app keeps no list of
  the PDFs someone opens until they turn it on, with "List what I open" in
  Papers or "Remember files" in Settings.
  Turning it off again forgets every entry and gives every grant back. Entries
  never go into a settings backup, and the database is excluded from device
  backups (ADR-0006).
- **Search** in All papers matches names and folders only. The full-text index stays
  opt-in and is not part of this decision.

## Consequences

- Someone using the unlocked phone can see the names and first pages of recent
  documents, except for those on guard. App Lock and the Settings switch address that; `THREAT_MODEL.md` says so.
- A document that was moved or deleted no longer opens. The app says so and
  offers to remove the entry.
- iOS needs security-scoped bookmarks behind the same channel
  (`dev.paperwarden/library`). Until that exists, nothing is remembered there.
