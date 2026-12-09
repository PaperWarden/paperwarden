# License decision

**Status:** Accepted for the initial public release.

PaperWarden uses the Apache License 2.0. It is permissive, includes an express
patent grant, and fits the project's intent to remain broadly reusable.

The decision must continue to account for the exact mobile builds and distribution terms
of PDFium, qpdf, LibreOffice components, Tesseract, OpenCV, and all transitive
native dependencies. Revisit this decision before 1.0 if the selected distribution
model or third-party obligations require a compatible adjustment.

## Compatibility review (2026-12-09, #6)

Checked against what is now in the app and what was studied
(`THIRD_PARTY_LICENSES.md`, `third_party/dependencies.json`):

- **Compatible.** Every component in the app is permissive or public domain
  (Apache-2.0, BSD, MIT, Zlib, IJG, FreeType, Unicode, libpng, SQLite's
  public domain). Apache-2.0 can ship with all of them, with their notices.
  No component is copyleft, so no source offer is owed.
- **Distribution model.** Free apps on Google Play, the App Store and
  F-Droid, with no backend. Nothing in these licences conflicts with that.
- **What would change the answer:**
  - LibreOffice (MPL-2.0, LGPLv3+). It was not adopted (PW-013, PW-014), but
    adopting it would add file-level copyleft and a source offer.
  - The `pdfium` crate (GPL-3.0), which was rejected (ADR-0007).
  - A GPL-only component of any kind. CI's licence check refuses any licence
    not on its approved list.
- **OpenCV** was not adopted (PW-016), and Tesseract (Apache-2.0) is a
  prototype, so neither affects this decision today.

**Recommendation:** keep Apache-2.0. `GOVERNANCE.md` makes licensing a
two-maintainer area, so this review needs the second maintainer's
confirmation, recorded on #6, before #6 closes.
