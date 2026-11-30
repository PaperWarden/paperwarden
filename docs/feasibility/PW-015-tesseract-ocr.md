# PW-015: Tesseract OCR prototype

**Issue:** #18  
**Date:** 2026-11-30  
**Result:** Feasible for printed text, with conditions. Tesseract 5.5.5's LSTM
engine, built from pinned source with Leptonica 1.87.0, reads the corpus's
OCR fixtures and a generated A4 page exactly, on Windows and on the Android
emulator. It finds quarter-turned and upside-down pages, writes a searchable
text layer that PaperWarden's own pre-check accepts, and stops when cancelled.
It adds about 2.6 MB of code and a 4.1 MB English model per ABI. Two
conditions come with it:
1. its time limit is not reliable inside the call (finding 1);
2. its C API does not contain C++ exceptions (finding 2).

Both point to the same isolated service as PDFium and qpdf. iOS is not tested
yet (#91's Mac work).  
**Decision record:** none yet. An ADR should follow once OCR runs in the
isolated service.  
**Evidence:** `docs/feasibility/evidence/PW-015/`

## What was built

- **Sources:** Tesseract 5.5.5 (GitHub tag archive), Leptonica 1.87.0
  (release asset), zlib 1.3.2, and the `eng` "fast" integer LSTM model from
  tessdata_fast 4.1.0. `scripts/fetch_tesseract.py` downloads over HTTPS only
  and checks the SHA-256 pinned in the script:
  - Leptonica's matches the digest GitHub records.
  - Tesseract's tag archive has no published digest, so it was pinned on
    first download.
  - The model's git blob ID matches GitHub's record.
- **Build:** `core/crates/ocr/build.rs` compiles all three with `cc`.
  - Tesseract's own `cmake/SourceLists.cmake` gives the file list, minus the
    legacy engine.
  - Leptonica is built with no image codecs (PNG, JPEG, TIFF, GIF, WebP,
    JPEG 2000) and with its messages compiled out.
  - zlib is built with `Z_PREFIX`, so it never clashes with qpdf's zlib.
  - The SIMD kernels are SSE 4.1 on x86_64 (chosen at run time) and NEON on
    arm64.
  - Graphics, OpenMP, libcurl, libarchive and the training tools are left out.
  - On Android, libc++ is linked statically, as for qpdf.
- **Binding:** no generated binding. `src/ffi.rs` is the crate's only
  `unsafe` code; it declares the C functions it calls and owns every handle
  in a guard. Notes:
  - The model is passed to `TessBaseAPIInit5` from memory, so Tesseract opens
    no file to read it.
  - Diagnostics go to the null device.
- **Images:** decoded by the `png` crate in safe Rust, then converted to 8-bit
  grey; no C code parses an image file.
  - The size in the PNG header is checked before pixel memory is allocated,
    up to 50 million pixels (an A4 page at 600 dpi is about 35 million).
  - The model's size and table-of-contents header are checked before
    Tesseract sees it.
- **Calls** (`src/lib.rs`):
  - `recognize`: text and mean confidence.
  - `detect_rotation`: the most confident of the four quarter turns, stopping
    early above 85.
  - `write_text_layer`: a one-page PDF holding only the recognised text,
    invisible, for overlaying on the page. Tesseract's renderer runs in
    text-only mode with its built-in glyphless font, and an existing output
    file is never overwritten.

  Every call takes a time limit and a `CancellationToken`. Tesseract checks
  both between words.
- **Devices:** Windows 11 (MSVC, debug tests), and the `PaperWarden_API_35`
  emulator (Android 15, x86_64), with debug tests and a release probe run
  with `adb shell`.

## Results

All 11 tests passed on Windows and on the emulator: 5 unit tests and 6
integration tests (`tests/ocr.rs`). On the corpus fixtures, both devices give
the same results:

| Case | Text | Confidence | Character error rate |
| --- | --- | --- | --- |
| `ocr/printed-line.png` | exact | 94 | 0 |
| `ocr/printed-line-rotated-90.png` | exact, found as a clockwise turn | 94 | 0 |
| The same line upside down | exact, found as a half turn | — | 0 |
| Half size (24 px text at 150 ppi) | exact | 94 | 0 |
| Low contrast (grey on grey) | exact | 94 | 0 |
| 5 % salt-and-pepper noise | exact | 75 | 0 |

**Full page, release build on the emulator** (`examples/ocr_probe`):
- The page is a generated A4 page with 7 lines of 11 pt Times, including
  numbers and punctuation. It is not committed, because it uses a system font.
- At 300 ppi it was read word for word at confidence 95, in 1.4 s, with a peak
  resident memory of 57 MiB.
- At 150 ppi it was exact in 0.66 s, peaking at 29 MiB.
- Turned a quarter, it was found and read exactly in 2.4 s.
- Emulator times are on the host's x86_64 CPU; phone CPUs will be slower.
  Measuring them on arm64 hardware is a follow-up.

**Text layer:** 139 KB for one line, most of it the embedded glyphless font.
`paperwarden-pdf-scan` accepts it with no notices: no scripts, actions,
links or repairs.

**Damaged models:** truncated, or overwritten after the table of contents,
both are refused as `InvalidModel`, with no crash.

## Size

Measured on arm64 (`aarch64-linux-android`), release build, stripped:

| Item | Bytes | Deflate level 6 |
| --- | --- | --- |
| `ocr_probe` (Tesseract, Leptonica, zlib, `png`, Rust std) | 2,970,896 | 1,407,673 |
| A plain Rust binary, same build (baseline) | 328,672 | 165,459 |
| **OCR code, difference** | **about 2.64 MB** | **about 1.24 MB** |
| `eng.traineddata` (fast) | 4,113,088 | 1,977,235 |

English OCR therefore adds about 6.8 MB installed and 3.2 MB downloaded per
ABI. Each further language adds its model: the fast models are mostly 1 to
15 MB.

## Findings

1. **The time limit is not enforced inside the call.** Tesseract checks its
   deadline and the cancel callback only between words. Page layout analysis
   runs before any word, and nothing interrupts it. A 50 ms limit on a page of
   30 lines stopped after 0.75 s on Windows and 2.4 s on the emulator. A hard
   bound needs the isolated service's process kill, as for PDFium (#59).
2. **C++ exceptions are not caught at the C API.** Unlike qpdf, Tesseract's C
   functions do not catch exceptions. One that escaped, in practice
   `std::bad_alloc`, aborts the process at the FFI boundary. In the app
   process that is a crash. In the isolated service, it only ends the job.
3. **Orientation without the legacy engine works.** Tesseract's orientation
   detector (`osd.traineddata`, 10.6 MB) needs the legacy engine. Trying the
   four quarter turns with the LSTM model found every rotated case. It costs
   up to four recognitions, about 1.7 times one in the rotated page case,
   because the right turn is confident and stops the search. It does not
   detect small skew; that belongs to scan correction (#19).
4. **The attack surface is small.** No C code parses a file: images arrive as
   pixels, and the model is a pinned, digest-checked file loaded from memory.
   User-supplied language packs would change that, since the threat model
   lists them as attacker-controlled. They must stay out until they get the
   same treatment as documents.
5. **Searchable PDF output needs one more step.** The text layer is written
   as its own PDF page. Merging it under or over the original page is a qpdf
   overlay, which `paperwarden-qpdf` does not expose yet.

## Follow-ups

- Run OCR in the isolated service. That covers findings 1 and 2, and then
  needs an ADR.
- Add a qpdf overlay to merge the text layer into a page, and verify it by
  extracting the text again with PDFium.
- Measure speed and memory on arm64 phone hardware, and on iOS with the Mac
  work (#91).
- Language packs: which to ship, and whether to fetch them on demand. The
  invariants allow no automatic fetching, so any download must be the user's
  explicit choice.

## Reproducing

```sh
python scripts/fetch_tesseract.py          # or --archives DIR for local copies
cd core
cargo test -p paperwarden-ocr -- --include-ignored --nocapture
```

For Android, build with the NDK's clang and clang++
(`--target x86_64-linux-android --no-run`, or `--release --example
ocr_probe`). Push the binaries, `tests/corpus/ocr/` and
`third_party/tesseract/tessdata/` with adb, then run the tests with
`PAPERWARDEN_CORPUS`, `PAPERWARDEN_TESSDATA` and `TMPDIR` set to the pushed
paths.
