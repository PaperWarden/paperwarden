# PW-044: qpdf in the isolated Android process

**Issue:** #80  
**Date:** 2026-11-29  
**Result:** Done. On Android, qpdf runs only in `RenderService`'s
`android:isolatedProcess`, under the same confinement as PDFium. On the
Android 15 emulator, every corpus PDF met its outcome through the service,
and a qpdf job past its time limit was killed with its process.  
**Decision record:** ADR-0008 (qpdf), ADR-0007 (the isolated service)  
**Evidence:** `docs/feasibility/evidence/PW-044/`

## Design

- **One confinement for both engines.** The watchdog, address-space ceiling
  and one-job-per-process rule moved out of the PDFium service into
  `paperwarden-service` (`run_confined`). PDFium (`paperwarden_pdf::service`)
  and qpdf (`paperwarden_qpdf::service`) both use it, so a process that
  rendered can never also transform, and the other way round.
- **qpdf works in memory.** An isolated process cannot open files by path:
  it only has the descriptors it is handed. QPDFJob works on paths, so the
  service uses qpdf's C API instead (`qpdf_read_memory`, `qpdf_write` to
  memory, page and object calls), declared by hand in `ffi.rs` like the rest.
  `transform_bytes` does rewrite, rotate, extract, encrypt and decrypt.
  - **Extract** copies only the chosen pages into a new, empty document.
    Removing the other pages instead would keep whatever still refers to them
    (outlines, names, forms), and their content with it.
  - **Rotate** adds to each page's own rotation, inherited values included.
  - Every result is opened again by qpdf (with the user password, for
    Encrypt) and must have the expected number of pages before it is written.
  - `QpdfProcessor`, the in-process path for iOS, now uses `transform_bytes`
    too, so both platforms run the same code. Merge still needs several
    staged inputs (#82).
- **The transform travels in memory.** The app encodes it
  (`Transform::encode`: a 4-byte tag, the operation, pages, passwords; at
  most 4 KiB, with an exact decoder). It crosses the method channel and
  Binder as a byte array, and `RenderService` hands it to Rust through a pipe.
  It is never written to a file, and each copy PaperWarden controls is
  cleared after use.
- **What the app checks.** `transform_pdf` runs the job in the app process:
  staging, PaperWarden's pre-check (except for Decrypt, whose input cannot be
  measured without its password), and verification of the result before
  export. An unencrypted result must pass the pre-check, and an encrypted one
  must at least be a PDF; qpdf checked both in the service. The app process
  only encodes the transform and never calls qpdf.
- **Statuses.** Five codes were added to the stable `ServiceStatus` list
  (14–18: transformed, transformed with repairs, outside the document, not
  verified, transform failed). A render answer to a transform, or a
  transform answer to a render, is treated as an engine failure.

## Results

Android 15 emulator (`PaperWarden_API_35`, x86_64), debug build,
`integration_test/transform_service_test.dart`: **6 of 6 passed**.

| Test | What it shows |
| --- | --- |
| Isolated process | qpdf answered from an isolated process, with a different pid and uid from the app and no Internet permission |
| Fresh process | two jobs, two processes |
| Job runner | rotate (`/Rotate 90` on all 3 pages), extract (pages 2–3), encrypt (`/AESV3`), decrypt with a wrong password (a typed error) and with the right one (no `/Encrypt`, no password in the output) |
| Outside the document | extracting from page 4 of 3 is a typed error |
| Killed job | a damaged file qpdf needs 2.7 s to give up on is killed 1.18 s into a 200 ms job (the watchdog fires 500 ms after the limit); through the job runner the job ends as a typed error with no workspace left, and the next job runs in a new process |
| Corpus | all 16 PDF fixtures met their outcome through the service (`android-x64-emulator.jsonl`) |

Corpus results, as for the in-process qpdf runs (PW-012):

| Outcome | Fixtures | Result |
| --- | --- | --- |
| accept | 5 | rewritten, no notices |
| repair | 5 | rewritten with the "repaired" notice |
| neutralize | 2 | rewritten and flagged by the pre-check |
| bound | 3 | deep nesting and the flate bomb refused by the pre-check; the extreme page size rewritten |
| reject | 2 | refused: "the PDF has no content" |

A job takes about 0.6 s (1.0 s for `large-image`), almost all of it binding
a new service process, which happens once per job by design.

Host tests: `transform_bytes` and the service job against the corpus, with
typed errors (`cargo test -p paperwarden-qpdf -- --include-ignored`); the
bridge's job, status mapping and verification with stand-in services
(`cargo test -p paperwarden_bridge`). Deliberately breaking rotation,
extraction, the deadline, the verifier or the pre-check fails them.

## Merge in the service (#84)

`merge_pdfs` stages every input with `JobRunner::run_many` and pre-checks
each in the app; only the merge goes to the service. The Binder call carries
one descriptor per input, and `RenderService` writes a handoff into the
job's in-memory pipe: the input count, each descriptor (detached for Rust to
own), then the encoded transform. Rust parses it strictly (`split_handoff`)
and merges with `merge_bytes` under the same confinement.

Rerun on the emulator on 2026-11-29 with the corpus from #67 (22 PDFs): **7
of 7 passed**, including a merge of 3 + 1 + 3 pages through the service (7
pages) and a second input that is not a PDF, refused before the service was
asked. All 22 corpus PDFs met their outcome, the encrypted ones included: the
three that open without a password were rewritten, the one that needs a
password was refused, and the encrypted bomb and encrypted JavaScript were
caught by the pre-check (`android-x64-emulator.jsonl`).

## Findings

1. **A page without `/Resources` is a repair.** qpdf warns about it, so a
   PDF built without that key comes back "repaired". It is required by the
   PDF specification; the device test's own PDF was missing it.
2. **qpdf cannot be interrupted inside a call, but its process can.**
   Between the time limit and the watchdog (500 ms later), a result that
   arrives late is discarded rather than written. After that, the process
   is killed.
3. **Decrypt skips the input pre-check.** It is the one transform whose input
   reaches qpdf unmeasured, so on Android it is contained only by the
   service. #67's password-aware pre-check could measure it first.
4. **The encrypted result is checked less in the app.** The pre-check cannot
   read it without the password, so the app only checks it is a PDF; qpdf
   reopened it with the password in the service.

## Reproducing

```sh
python scripts/fetch_qpdf.py
python scripts/fetch_pdfium.py android-x64
adb push tests/corpus /data/local/tmp/pw-corpus
cd apps/mobile
flutter test integration_test/transform_service_test.dart -d <device> \
  --dart-define=PW_CORPUS=/data/local/tmp/pw-corpus
```
