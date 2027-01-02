# Threat Model

**Status:** Reviewed 2026-12-09 after the feasibility spikes (PW-009 to
PW-017, #8). Review again when an engine or input type is added.

## Assets

- Original documents and their confidentiality and integrity.
- Extracted text, images, metadata, credentials, and signatures.
- Device storage, memory, CPU, battery, and application availability.
- Exported output correctness and authenticity.
- Release artifacts and signing material.

## Adversaries and untrusted input

Any document, archive, filename, metadata field, embedded object, link, font,
image, OCR language pack, imported workflow or settings backup file can be
attacker-controlled. A document provider chosen in the system picker is
untrusted too: it decides the bytes and the size it delivers.

## Trust boundaries

1. Operating-system file picker/share sheet to PaperWarden.
2. Flutter UI to the Rust FFI boundary.
3. Rust orchestration to native and third-party processing engines. On
   Android, PDFium and qpdf sit behind a process boundary as well: an
   isolated service process with no permissions, killed at the time limit
   and capped in memory (#59, #80).
4. Isolated temporary workspace to explicit user export.
5. Source repository and CI to signed release artifacts.
6. A picked file to its private copy (#89): the platform adapter copies at
   most the job input limit into a destination the core prepared, and the
   core checks it before anything reads it.
7. A settings backup file to the database (#64): parsed in safe Rust within
   size, count and depth limits, previewed, and written in one transaction;
   job history, the index and the privacy switches never travel in it.

On iOS there is no process boundary for engines: the helper process that
iOS 26 added has too little memory (ADR-0010). There, the pre-check is the
containment for the viewer (ADR-0007), and the tools that change files with
qpdf stay off. An engine that cannot be pre-checked, such as LibreOffice for
Office formats (PW-014) or Tesseract (PW-015), is not shipped.

## Required controls

- Validate type and structure before dispatch.
- Bound file size, decompressed size, nesting, dimensions, time, and memory.
- Canonicalize archive paths and reject traversal, absolute paths, and unsafe links.
- Never execute active document content or automatically resolve remote resources.
- Use new output files, verify outputs, and clean all temporary data.
- Treat engine crashes and malformed outputs as failed jobs.
- Keep release credentials out of source and restrict them to protected release jobs.

## High-impact failure cases

- Document disclosure or unintended network transmission.
- Arbitrary code execution through a parser or active content.
- Write outside the workspace or overwrite of an original.
- Persistent recovery of sensitive temporary data.
- Decompression/resource exhaustion causing device denial of service.
- Cosmetic-only redaction that leaves extractable content.
- Compromised dependency or release pipeline.

## Data at rest

Local data relies on Android file-based encryption and iOS Data Protection in
app-private storage, and is excluded from backups. This protects a lost or
stolen device that is off or locked. It does not protect an unlocked device in
someone else's hands, or a rooted or jailbroken one; keeping the index
contentless and history clearable limits what such an attacker can read
(`docs/feasibility/PW-017-sqlite-fts.md`).

App Lock is a courtesy barrier on such a device: it keeps someone holding it
out of the app and the app out of screenshots, with a bounded number of PIN
tries. It encrypts nothing, and does not stop anyone who can read the app's
storage. The list of remembered files (ADR-0009) is off until the user turns
it on. It shows document names and first pages, but no page of a document on
guard, to whoever holds an unlocked device; App Lock covers it, and turning it
off forgets them.

## Known unknowns

Resolved by the spikes: PDFium and qpdf containment on Android (isolated
service), PDFium and qpdf packaging, SQLite storage, and the bridge.

Still open:

- **OCR containment.** Tesseract's deadline only holds between words, and its
  C API does not catch C++ exceptions (PW-015). It needs the isolated service
  before it ships, and has no answer yet on iOS.
- **User-supplied OCR language packs** stay unsupported until they get the
  same treatment as documents. Only pinned models are used.
- **System SQLite on iOS** follows Apple's releases. The oldest supported
  version (iOS 17) still has to be checked on a device.
- **Engine update cadence.** Every native engine needs a release within days
  of a security fix. The LibreOffice record (52 advisories in 2026, PW-013)
  is why it was not adopted.
- **Release signing** rests on one maintainer's key, kept offline and never seen
  by a build or CI (`docs/project/RELEASE_CHECKLIST.md`). Builds are not
  reproducible yet, so users trust that maintainer's computer.

The PDF pre-check (`docs/security/pdf-precheck.md`) does not yet bound inline
images, sampled functions, Type 3 fonts or JBIG2 and CCITT codestreams beyond
their declared size. It decrypts PDFs that open without a password in memory
to measure them, and refuses those that need one.

