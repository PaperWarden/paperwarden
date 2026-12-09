# PW-014: LibreOffice on iOS, desk study

**Issue:** #17  
**Date:** 2026-12-09  
**Result:** Not recommended. LibreOffice would be even harder to justify on
iOS than on Android (PW-013). It is very large, and on iOS it could not be
contained: Office files would be parsed inside the app's own process. Office
formats stay at `Research` in `SUPPORTED_FORMATS.md`.  
**Scope of this study:** documents and published facts only. No build was
made, and an iOS build of LibreOffice needs a Mac.  
**Decision record:** none. Adopting LibreOffice would need an ADR.

## What exists

- **Collabora Office for iOS** is the LibreOffice-based office app on the App
  Store. Collabora describes it as LibreOffice's core together with the
  Collabora Online server code and its JavaScript user interface, all running
  on the device with no server.
- **Size:** App Store listings show a download of about 460 to 480 MB
  (version 25.04.x, iOS 16.5 or later). A FOSDEM talk on the port names
  LibreOffice's code size as the main obstacle, because of Apple's limits on
  executable size at the time.
- By comparison, PDFium adds about 7 MB to the iOS app (ADR-0007), and the
  whole PaperWarden Android app is 23 to 31 MB per ABI today (PW-010).

## Why it does not fit PaperWarden on iOS

1. **No containment.** iOS gives an app no separate process
   (ADR-0007, "iOS residual risk"). For PDFium, PaperWarden accepts that
   because a Rust pre-check refuses hostile PDFs before PDFium sees them, and
   because PDFium is built without JavaScript or XFA. No such pre-check exists
   for Office formats. LibreOffice would parse every DOCX, XLSX, PPTX, ODF,
   DOC, XLS and PPT file in the app process: the same import code that had
   24 memory-corruption advisories in 2026 (PW-013,
   `evidence/PW-013/advisories-2025-2026.md`). A crash would take down the
   app, and an exploit would run with the app's access to the user's
   documents.
2. **Size.** Even a trimmed, import-and-export-only LibreOffice would
   probably add tens to hundreds of megabytes. That is an inference from the
   Collabora app, which also carries its user interface and fonts.
3. **Updates.** The same burden as on Android: rebuild and release within
   days of each advisory batch, five of them in November 2026 alone.
4. **Licensing** is the same as on Android: MPL-2.0, much of it also
   LGPLv3+, with a source offer for each binary release (PW-013). App Store
   distribution is not itself a blocker, as Collabora's app shows.

## Recommendation

- Do not adopt LibreOffice on iOS.
- If Office documents matter later, look at narrower options that keep
  parsing in safe Rust: text and structure extraction for DOCX and ODT
  (PW-013's suggestion), or conversion that runs only where it can be
  contained.
- Any plan for Office conversion must answer the iOS containment question
  first, because the platform offers no process boundary.

## Sources

- Apple App Store, "Collabora Office" (id1440482071), listings read
  2026-12-09.
- Collabora Productivity, "Collabora Office for Android & iOS"
  (collaboraoffice.com).
- FOSDEM 2019, "LibreOffice on iOS" (av.tib.eu/media/44193).
- `docs/feasibility/PW-013-libreoffice-android.md` and ADR-0007, in this
  repository.
