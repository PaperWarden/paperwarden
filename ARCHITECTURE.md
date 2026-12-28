# Architecture

## Context

PaperWarden processes attacker-controlled documents on mobile devices with no
production backend. The architecture prioritizes isolation, bounded resource use,
verifiable outputs, portability, and reproducible releases.

## Layers

| Layer | Technology | Responsibility | Status |
| --- | --- | --- | --- |
| UI | Flutter + Dart | Navigation, viewer, tools, settings, all user-facing wording | ADR-0001 |
| State | Riverpod | Local feature and job state | ADR-0001 |
| Core | Rust | Validation, job orchestration, limits, workspaces, export, metadata, security, search | ADR-0002 |
| Bridge | flutter_rust_bridge / FFI | Narrow, generated Flutter-to-Rust contract | ADR-0005 |
| PDF rendering | PDFium | Pages and page text | ADR-0007 |
| PDF structure | qpdf | Rewrite, rotate, extract, merge, encrypt, decrypt | ADR-0008 |
| Office conversion | none | LibreOffice studied and not adopted (PW-013, PW-014) | Research |
| OCR | Tesseract (LSTM only) | Offline printed-text recognition | Prototype (PW-015); ships only in the isolated service |
| Image processing | Safe Rust, no dependencies | Page detection, perspective, deskew, lighting | Prototype (PW-016) |
| Local data | SQLite + contentless FTS5 | Settings, job history, workflows, optional local index | ADR-0006 (system SQLite on iOS) |
| Android | Kotlin | SAF picking and saving, isolated render service transport | Thin adapters |
| iOS | Swift | Files picking and saving, storage location, PDFium's path | Thin adapters |

"Prototype" and "Research" engines stay out of the app until an ADR accepts
them on evidence of mobile packaging, licensing, performance and binary-size
impact (`docs/adr/README.md`).

## Processing boundary

```text
selected file
  -> validate
  -> isolated temporary workspace
  -> process locally with bounded resources
  -> verify output
  -> explicit save/export
  -> cleanup
```

The Rust core owns this lifecycle. Feature modules must not invent independent
temporary-file or export behavior.

### Engines in a separate process

An engine that cannot be held to PaperWarden's bounds in-process runs in a
disposable process of its own, inside the same lifecycle. The job runner still
stages, validates, pre-checks and verifies in the app process; only the engine
step crosses over, as file descriptors for the staged input and the empty
output.

- **PDFium on Android** (#59, ADR-0007) runs in `RenderService`, an
  `android:isolatedProcess` alone in `:pdfium`: a fresh user id with no
  permissions, no network and no access to the app's files. Rust
  (`paperwarden_pdf::service`) confines that process before PDFium loads: an
  address-space ceiling and a watchdog that kills it at the time limit. One
  process serves one job. The app process never maps `libpdfium.so`.
- **qpdf on Android** (#80, ADR-0008) runs in the same service under the
  same confinement (`paperwarden_service`, shared by both engines, so one
  process still serves one job). The isolated process cannot open files by
  path, so qpdf transforms the document in memory from the descriptors, and
  reopens its result to check the page count before writing it. The app
  process only encodes the transform; it never calls qpdf.
- Kotlin there is transport only: binding, Binder, file descriptors, JNI.
- iOS has no equivalent that is large enough (ADR-0010). There, the pre-check
  is the containment for the viewer, and the qpdf tools stay off.

## Who owns what (reviewed 2026-12-09, #9)

- **Flutter** owns presentation and wording, and holds state in Riverpod. It
  never parses document bytes. It passes paths and typed values across the
  bridge, and words the typed results (`document_copy.dart`, `backup_flow.dart`).
- **Rust** owns every decision about content: validation, limits, workspaces
  and their cleanup, engine dispatch, output verification, export to a new
  file, the database and its backup format. A rule that protects the user
  lives here, so both platforms get it.
- **The bridge** carries typed requests, results and errors. Errors carry
  categories and numeric codes, never document text or SQLite messages.
- **Kotlin and Swift adapters** only move bytes and handles. They show the
  system pickers and copy a picked file into a destination the core
  prepared (#89). They save exported bytes where the user picks (#64), report
  app-private directories, and on Android transport a job to the isolated
  service. They never interpret content.
- **Engines** (PDFium, qpdf) are reached only through the job runner, behind
  the pre-check, and on Android only in the isolated service process. On iOS,
  which has no such process, PDFium renders in the app process behind the
  same pre-check and the render bounds (#91, ADR-0007); the Swift adapter
  only reports where the embedded framework is.
- **Import:** a file enters as a private copy in a fresh workspace (#89), then
  passes the pre-check before any engine sees it.
- **Export:** the core writes verified output to a new path, never over an
  existing file or the original. Saving that output elsewhere is the user's
  explicit choice through the system's save dialog.

## Repository boundaries

- UI code does not parse hostile document structures.
- Native adapters expose narrow platform capabilities to the core/application.
- Processing engines are wrapped behind traits and capability checks.
- Generated bridge artifacts are reproducible and checked in CI once introduced.
- Optional local indexing is opt-in, clearable, and never a hidden copy of originals.

## Network posture

The 1.0 product has no network-dependent path. Build and release tooling may use
the network in CI; production application code may not silently gain that ability.

