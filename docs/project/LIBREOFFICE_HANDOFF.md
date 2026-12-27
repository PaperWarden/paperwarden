# LibreOffice handoff: Word, Excel and PowerPoint conversions

Written 2026-12-23 for whoever builds LibreOffice for PaperWarden, on a Linux
machine. It is the only planned Android feature that is not built. Read this
file, then `docs/feasibility/PW-013-libreoffice-android.md`.

**Goal:** convert DOC, DOCX, ODT, RTF, XLS, XLSX, ODS, PPT, PPTX and ODP to
PDF, offline, on Android. PDF is enough: every other tool in the app then
works on the result.

**This is not approved yet.** PW-013 recommended against it. Steps 1 to 3
below produce the numbers; step 4 asks the maintainers. Do not put LibreOffice
in the app before the decision record is accepted.

## 1. The machine

- Linux (Ubuntu 24.04 works in WSL2 too), 16 GB of memory plus swap, more is
  better.
- 60 to 80 GB of free disk. This is an estimate; the source, the Android
  tools and the build output all need room.
- Android SDK and NDK. The NDK version is the one the LibreOffice release asks
  for in its `README.cross` and `configure.ac`, not PaperWarden's.
- Several hours for the first build.

## 2. Build

Build the newest **release tag**, never `master`: security fixes come in
releases. Start with 64-bit ARM only.

`autogen.input`:

```text
--with-distro=LibreOfficeAndroidAarch64
--with-android-sdk=/path/to/sdk
--with-android-ndk=/path/to/ndk
--disable-scripting
--disable-extensions
--disable-database-connectivity
--disable-pdfimport
--disable-avmedia
--disable-sdremote
--disable-online-update
```

Then `./autogen.sh && make`. These options were read from `configure.ac` on
2026-12-23 but **have not been tried together on Android**. If one breaks the
build, write down which and why. Do not drop it silently.

They matter because the product rules forbid what they remove: macros and
scripts, extensions, database links, and anything that fetches from the
network (`PRODUCT_INVARIANTS.md`). `solenv/bin/native-code.py` decides which
components are linked in; cutting it down is the main way to a smaller and
safer library. Check the finished library for what is left: no Java, no Basic,
no Python, no HTTP client.

The product is one library, `liblo-native-code.so`, driven through
LibreOfficeKit: `documentLoad`, then `saveAs` with the format `pdf`.

## 3. Measure, outside the app first

A small command-line program run with `adb shell` is enough. For each number,
note the phone or emulator.

| Question | Why it matters |
| --- | --- |
| Size of the library and its resource files, per ABI | PDFium adds about 7 MB; the LibreOffice viewer app is about 80 MB |
| Can it start **without a writable folder** and with resources read from file descriptors or the APK? | The isolated service cannot open the app's files. This decides whether it is possible at all, so try it first |
| Time from start to first PDF | Every job gets a new process, so every conversion pays this |
| Peak memory on ordinary and hostile files | The service limits memory |
| Does each file in `tests/corpus/*/office` convert, or fail cleanly? | A crash is acceptable inside the service, a wrong result is not |
| The same for DOC, RTF, XLS, ODS, PPT, PPTX and ODP | The corpus has only DOCX, ODT and XLSX today. Add small files for the others, each with its source and license in `manifest.json` |
| Do real documents look right? | Fonts: a missing one changes the layout. Only fonts with a free license can ship |

## 4. Ask

Write the next ADR in `docs/adr/` with the results and open a pull request. A
maintainer other than its author has to accept it (`GOVERNANCE.md`,
`docs/adr/README.md`). It must answer:

- who rebuilds and releases within days of a LibreOffice security update
  (there were five batches in November 2026 alone);
- whether Office support is a separate download on Google Play, so that
  others keep a small app;
- iOS: PW-014 says no, because iOS cannot isolate it.

## 5. Put it in the app, once accepted

Follow what PDFium, qpdf and Tesseract do. Nothing here is new design.

1. **Fetch script** like `scripts/fetch_pdfium.py`: a pinned build, checked by
   SHA-256. Never commit the binary.
2. **Rust crate** `core/crates/office`: the only place that calls
   LibreOfficeKit, with a `service::serve` that confines the process through
   `paperwarden_service` before the library loads. `core/crates/ocr` is the
   closest example.
3. **Pre-check** in the app process, before the service sees a file.
   `core/crates/inspect` already recognises Office files by content and finds
   macros, outside links and unsafe archives; use its limits and refuse what
   it calls dangerous.
4. **Service:** a new transaction in `RenderService.kt` beside `OCR` and
   `SCAN`, and its JNI entry in `core/crates/bridge/src/service_jni.rs`.
   LibreOffice starts its own threads and is much bigger than the others, so
   give it its own `isolatedProcess` service if the memory limit differs.
5. **Bridge:** a call in `core/crates/bridge/src/api/convert.rs` that runs
   through `JobRunner`. The output check is the PDF pre-check that
   `transform_pdf` uses.
6. **Screen:** one more choice in `apps/mobile/lib/screens/convert_screen.dart`,
   replacing the line that says why Office files are not offered. The picker
   needs the Office types in `PdfPicker.kt` (`PICKABLE`).
7. **Records:** `third_party/dependencies.json`, `THIRD_PARTY_LICENSES.md`
   (MPL-2.0 needs a link to the exact source), the in-app licenses,
   `SUPPORTED_FORMATS.md` (Experimental), `THREAT_MODEL.md`, `CHANGELOG.md`.
8. **Tests:** the corpus through the real service on a device, like
   `integration_test/convert_test.dart`, and a check that the app process
   never loads the library (`scripts/check_render_service.py`).

## Rules that must hold

- The app never asks for the `INTERNET` permission.
- LibreOffice never runs in the app's own process.
- Macros and scripts never run, and nothing remote is fetched.
- The original file is never changed.
- One job, one process, with a time and a memory limit.
