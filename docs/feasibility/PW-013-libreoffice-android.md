# PW-013: LibreOffice on Android, desk study

**Issue:** #16  
**Date:** 2026-11-30  
**Result:** Not recommended now. LibreOffice is the only realistic engine for
broad local Office and OpenDocument conversion, and it does run on Android.
But it would make the app roughly ten times larger. It also brings an attack
surface that has had 52 security advisories in 2026, 24 of them memory
corruption in file import. And it has not yet been shown to work inside
PaperWarden's isolated service. Office formats stay at `Research` in
`SUPPORTED_FORMATS.md`.  
**Scope of this study:** documents and published facts only. No LibreOffice
build was made and no corpus file was converted; see "Not tested".  
**Decision record:** none. Adopting LibreOffice would need an ADR after the
hands-on spike below.  
**Evidence:** `docs/feasibility/evidence/PW-013/`

## What LibreOffice on Android is

- **One native library.** The Android build links the LibreOffice core,
  limited to "essential services", into one shared library,
  `liblo-native-code.so`, bundled with the app (LibreOffice's Android
  documentation). `solenv/bin/native-code.py` chooses which components are
  linked in.
- **Embedding API.** Apps drive it through LibreOfficeKit (LOK). Conversion is
  `documentLoad` followed by `saveAs` with a target format, the same pattern
  desktop tools such as `lloconv` use. The Android viewer calls LOK from Java
  (`org.libreoffice.kit`). A Java `saveAs` path on Android was not confirmed.
- **Threads.** LOK calls must come from one thread. LOK starts its own native
  "soffice" thread where LibreOffice runs, and third-party wrappers state one
  LOK instance per process. Both fit PaperWarden's model of a fresh process
  per job (#59, #80).
- **Maintained.** The Document Foundation's *LibreOffice Viewer* for Android
  follows core releases: 26.2.5.2 in July 2026 and 26.2.7.3 on F-Droid in
  November 2026. It views ODF, DOCX, XLSX and PPTX, and legacy DOC, XLS and
  PPT. Collabora Office for Android uses the same engine; its newest release
  found was 25.04.9.1.

## Size

| Build | Size (third-party listings) |
| --- | --- |
| LibreOffice Viewer 7.6.6.3, arm64-v8a APK | about 79 MB |
| LibreOffice Viewer 7.6.7.2, per-ABI APKs | about 78 to 87 MB |
| LibreOffice Viewer, universal APK | about 274 MB |
| Collabora Office 24.04 and 25.04, universal | about 253 to 256 MB |

PDFium, for comparison, adds about 6.6 MB per ABI (PW-010). Even trimmed to
import and export filters only, LibreOffice would probably grow each per-ABI
download by several tens of megabytes. That is an inference from the viewer
APKs, which also carry UI and fonts. Only a build measures it.

## Security record

From LibreOffice's advisories page, counted by announcement date; the full
list is in `evidence/PW-013/advisories-2025-2026.md`:

| Year | Advisories |
| --- | --- |
| 2022 | 5 |
| 2023 | 5 |
| 2024 | 4 |
| 2025 | 6 |
| 2026 | 52 |

Of the 58 from 2025 and 2026, by this study's own classification:

- **24** are memory corruption while importing a file, image or font format:
  PPT, OOXML, ODF, Calc tracked changes, DXF, EMF/EMF+/WMF, PICT, HWP, dBASE,
  CFF fonts, PDF import, and VSDX through libvisio;
- **8** are macros or scripts running without the security check;
- **17** are links, data sources, media or URLs reading local files or
  fetching remote ones (local file inclusion, SSRF), or running something;
- **9** are other file writes, cryptography or trust issues.

What this means for PaperWarden:

1. **Import is the attack surface.** The 2026 import bugs are the same class
   PDFium's isolation exists for (ADR-0007, #59). LibreOffice could only ever
   run in a fresh `android:isolatedProcess` per job, under the same memory
   ceiling and time limit, never in the app process.
2. **Most non-memory issues are features PaperWarden forbids.** Macros, Basic,
   Java, HSQLDB and JDBC, data links, linked media and URL fetching are all
   things the product invariants already forbid: no active content, and no
   automatic fetching of remote resources. A PaperWarden build would have to
   leave them out at build time, not just switch them off at runtime. An
   isolated process without the Internet permission is a second barrier for
   the fetch cases.
3. **The update burden is real.** In November 2026 alone there were five
   batches. Shipping LibreOffice means rebuilding and releasing within days of
   each batch, or leaving known import bugs in users' hands.

## Licensing

- LibreOffice is under MPL-2.0, with much of the code also under LGPLv3+.
  MPL-2.0 is file-level copyleft. Shipping it as a separate library next to
  Apache-2.0 code is allowed, but each binary release must make the source of
  the covered files available and tell recipients how to get it (MPL-2.0
  §3.2).
- Bundled third-party code and assets carry their own terms, as Debian's
  `copyright` file shows: Apache-2.0 parts, GPL-2+ icon themes, and fonts
  under the Open Font License. Each would need a line in
  `third_party/dependencies.json` and a notice. That is exact-build work for
  #7.
- F-Droid and Google Play both distribute LibreOffice Viewer, so app-store
  distribution itself is not a blocker.

## Process isolation: open questions

These decide feasibility and can only be answered by a build:

- **Read-only resources.** Can LOK start in an isolated process? It needs its
  `program/` and `share/` resources. An isolated process can read the APK but
  no app storage. Whether the Android build reads them from the APK or
  unpacks them first is not documented.
- **Writable profile.** LOK expects a writable user profile and temporary
  directory. An isolated process has no writable app storage, so these would
  have to be passed in as descriptors, kept in memory, or disabled.
- **Startup cost.** LOK initialisation in a fresh process for every job is
  unmeasured. On desktop it takes seconds.
- **Memory.** Peak memory while converting typical and hostile Office files,
  against a ceiling like the render service's.

## Not tested

- No build. A LibreOffice Android build runs on a Linux host. It needs tens
  of gigabytes of disk and many hours, and LibreOffice's documentation notes
  16 GB of memory plus swap to link with symbols. This study's machine had
  31 GB free.
- None of the corpus's 10 Office fixtures was opened.
- Sizes come from third-party APK listings, not a measured build.

## Recommendation

1. Do not adopt LibreOffice now. Keep Office formats unadvertised.
2. If Office conversion becomes a priority, run a hands-on spike on a Linux
   build host:
   - an import-and-export-only build with scripting, Java, database
     connectivity and remote resources left out;
   - LOK started in an isolated service with descriptors only;
   - the Office corpus converted to PDF and verified by the PDF pipeline;
   - size, startup and peak memory measured per ABI.
   Then write the ADR on that evidence.
3. Consider a narrower route first, and track it as a separate issue: text and
   structure extraction for DOCX and ODT in Rust, for viewing without
   conversion. It has a far smaller attack surface, but its fidelity is much
   lower.

## Sources

- LibreOffice, "Android" (docs.libreoffice.org/android.html), last updated
  2023-07-30.
- LibreOffice, "Security Advisories"
  (libreoffice.org/about-us/security/advisories/), read 2026-11-30.
- LibreOfficeKit, docs.libreoffice.org/libreofficekit.html; `lloconv`
  `convert.cc` (sources.debian.org).
- F-Droid, `org.documentfoundation.libreoffice`; APKMirror listings for
  LibreOffice Viewer and Collabora Office (third-party, sizes only).
- Debian `libreoffice` copyright file; Mozilla Public License 2.0.
