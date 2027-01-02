# Third-Party Licenses

Reviewed 2026-12-09 (#7). PDFium, qpdf, Tesseract (from #116) and SQLite are
in the app.

Before adopting a dependency, record its exact package/build, version, source,
license/SPDX identifier, copyright notice, distribution obligations, platform,
and whether it processes attacker-controlled content.

The machine-readable inventory is `third_party/dependencies.json`. CI requires
every locked Cargo and Dart/Flutter package to have an exact version, source,
scope, and approved SPDX license identifier in that inventory. Native engines
must not be added until their redistribution obligations are reviewed here.

## Summary for distribution

- **Every component in the app is under a permissive licence or in the
  public domain:** Apache-2.0, BSD, MIT, Zlib, IJG, FreeType, Unicode,
  libpng, and OFL-1.1 for the font. None is copyleft for the app's code, so
  **no source offer is owed**. The project's
  Apache-2.0 licence is compatible with all of them
  (`docs/project/LICENSE_DECISION.md`).
- **Notices are owed:** each section below lists the licence texts and
  credits the app must show in its open-source notices. The app shows them
  under Settings → About → Open-source licenses.
- **App stores:** none of these licences restricts distribution through
  Google Play, the App Store or F-Droid.
- **Rejected for licence reasons:** the `pdfium` crate (GPL-3.0). FreeType's
  GPL-2.0 alternative is not elected.

## PDFium (in the app, ADR-0007)

- **Build:** `bblanchon/pdfium-binaries` `chromium/8125` (PDFium 158.0.8125.0),
  non-V8, non-XFA; per-asset SHA-256 pinned in `scripts/fetch_pdfium.py`.
- **Processes attacker-controlled content:** yes, every PDF the user opens.
- **PDFium:** BSD-3-Clause (some files Apache-2.0).
- **Bundled in the library:**

  | Component | License |
  | --- | --- |
  | FreeType | FreeType License; GPL-2.0 alternative not elected |
  | HarfBuzz | MIT ("Old MIT") |
  | ICU | Unicode-3.0 |
  | libjpeg-turbo | IJG, BSD-3-Clause and Zlib |
  | libpng | libpng-2.0 |
  | zlib | Zlib |
  | OpenJPEG | BSD-2-Clause |
  | Little CMS | MIT |
  | Anti-Grain Geometry 2.3 | permissive AGG license |
  | Abseil, Highway, cpu_features | Apache-2.0 |
  | dragonbox, libunwind, llvm-libc | Apache-2.0 WITH LLVM-exception (dragonbox also Boost-1.0) |
  | fast_float, simdutf | MIT |
  | Catapult | BSD-3-Clause |

  The GPLv3 text in ICU's notice is the Autoconf exception for build scripts
  that are not part of the library.
- **Obligations:** ship every notice from the package's `licenses/` directory in
  the app's open-source notices. Include the FreeType credit ("Portions of this
  software are copyright The FreeType Project (www.freetype.org)") and the IJG
  statement ("This software is based in part on the work of the Independent
  JPEG Group").
- **Rust binding:** `pdfium-render` (MIT OR Apache-2.0) and its crates, at the
  versions recorded in `third_party/dependencies.json`.

## qpdf (in the app, ADR-0008)

- **Build:** compiled from upstream source by `core/crates/qpdf/build.rs`,
  with qpdf's native crypto only (no OpenSSL or GnuTLS). The release archives
  and their SHA-256 digests are pinned in `scripts/fetch_qpdf.py`.
- **Processes attacker-controlled content:** yes, every PDF a structure tool
  is given.

  | Component | Version | License | Source |
  | --- | --- | --- | --- |
  | qpdf | 12.4.2 | Apache-2.0 (Artistic-2.0 also offered for old versions; not elected) | github.com/qpdf/qpdf releases |
  | qpdf's Rijndael (`rijndael.cc`) | bundled | public domain | qpdf |
  | qpdf's SHA-2 (sphlib 3.0) | bundled | MIT | qpdf |
  | zlib | 1.3.2 | Zlib | github.com/madler/zlib releases |
  | IJG libjpeg | 9f | IJG | ijg.org |

- **Obligations:** ship qpdf's `LICENSE.txt` and `NOTICE.md` (Apache-2.0
  section 4), the sphlib MIT notice from `NOTICE.md`, the zlib license, and
  the IJG statement ("This software is based in part on the work of the
  Independent JPEG Group") in the app's open-source notices.
- **Rust binding:** none from crates.io. PaperWarden declares the C
  functions it calls (`core/crates/qpdf/src/ffi.rs`). Beyond `cc`
  (build-only), the crate depends on `zune-jpeg` (also used by OCR) and
  `jpeg-encoder` 0.7.1 for Compress (#118), both safe Rust and both
  recorded in `third_party/dependencies.json`. Compress decodes and
  re-encodes images only in the isolated service.
- **`jpeg-encoder` (#118):** "(MIT OR Apache-2.0) AND IJG"; PaperWarden
  elects MIT. Its IJG term is the same one IJG libjpeg carries above and is
  met by the same notice. `deny.toml` and `scripts/check_licenses.py` allow
  IJG for this crate only.

## Tesseract OCR (PW-015; in the app's isolated service from #116)

- **Build:** compiled from upstream source by `core/crates/ocr/build.rs`:
  the LSTM engine only (legacy engine, graphics, OpenMP, libcurl, libarchive
  and training tools left out), and Leptonica with no image codecs, only
  zlib. Archives, model and SHA-256 digests are pinned in
  `scripts/fetch_tesseract.py`.
- **Processes attacker-controlled content:** pixels only, and only in the
  Android `isolatedProcess` service. Images are decoded by the `png` and
  `zune-jpeg` crates in safe Rust; no C code parses an image file. The model
  is a pinned file shipped in the APK, never one a user supplies.

  | Component | Version | License | Source |
  | --- | --- | --- | --- |
  | Tesseract | 5.5.5 | Apache-2.0 | github.com/tesseract-ocr/tesseract tag archive |
  | Leptonica | 1.87.0 | BSD-2-Clause | github.com/DanBloomberg/leptonica releases |
  | zlib (second copy, `Z_PREFIX`) | 1.3.2 | Zlib | github.com/madler/zlib releases |
  | `eng.traineddata` (tessdata_fast) | 4.1.0 | Apache-2.0 | github.com/tesseract-ocr/tessdata_fast |

- **Obligations:** ship Tesseract's `LICENSE` (Apache-2.0, section 4),
  Leptonica's `leptonica-license.txt`, and the zlib license in the app's
  open-source notices. Done in #116: `apps/mobile/assets/licenses/` and
  `lib/legal/native_licenses.dart`. Tesseract's sources carry no `NOTICE`
  file. A
  file-by-file review of bundled third-party code in this exact build is
  part of #7.
- **Rust binding:** none from crates.io. PaperWarden declares the C
  functions it calls (`core/crates/ocr/src/ffi.rs`). The crate adds `png`,
  `zune-jpeg` and their dependencies, recorded in
  `third_party/dependencies.json`.

## SQLite (in the app, ADR-0006)

- **Build:** on Android and the desktop builds, compiled from the amalgamation
  that `libsqlite3-sys` bundles (version in the inventory). On iOS the
  system's own SQLite is used (ADR-0006, amended 2026-11-30) and nothing is
  bundled.
- **Processes attacker-controlled content:** only through the settings
  backup import, which is parsed in Rust before SQLite stores anything (#64).
- **Licence:** public domain (SQLite's blessing); no notice is required. The
  Rust crates `rusqlite` and `libsqlite3-sys` are MIT.

## Schibsted Grotesk (the app's font)

- **Files:** `apps/mobile/assets/fonts/`, the weights 400, 600, 700 and 800
  made with fontTools from the variable font in the `google/fonts` repository
  (`ofl/schibstedgrotesk`). Bundled, never fetched.
- **License:** OFL-1.1, Copyright 2023 The Schibsted Grotesk Project Authors.
  The licence declares no Reserved Font Name, so the made weights may keep the
  name.
- **Processes attacker-controlled content:** no. It draws PaperWarden's own
  text; pages in documents are drawn by PDFium.
- **Obligations:** ship the licence text with the font. It is in
  `apps/mobile/assets/licenses/schibsted-grotesk-OFL.txt` and shown in the
  open-source notices.

## Studied and not adopted

| Component | Licence | Why not | Record |
| --- | --- | --- | --- |
| LibreOffice (Android) | MPL-2.0, much also LGPLv3+ | Size, 52 advisories in 2026, isolation unproven | PW-013 |
| LibreOffice (iOS) | as above | No process boundary on iOS; about 460–480 MB | PW-014 |
| OpenCV | Apache-2.0 | Megabytes of C++ for what safe Rust does in about 54 KB | PW-016 |
| `imageproc` | MIT, plus 30 crates | Supply chain out of proportion to its use | PW-016 |

None of them is in any build. Adopting one needs an ADR and this review
again.
