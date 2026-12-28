# Open maintainer decisions

Recorded on 2026-12-09 for #4, after a consistency review of the Phase 0
documents. Close an item here when it is decided, and note where.

## Consistency review: what was checked and fixed

The Phase 0 documents were read against each other and against the
repository: `VISION.md`, `ROADMAP.md`, `PRODUCT_INVARIANTS.md`,
`ARCHITECTURE.md`, `THREAT_MODEL.md`, `ENGINEERING_STANDARDS.md`,
`GOVERNANCE.md`, `SECURITY.md`, `PRIVACY.md`, `SUPPORTED_FORMATS.md`,
`THIRD_PARTY_LICENSES.md`, the ADRs and `docs/project/LICENSE_DECISION.md`.

Fixed in the same change:

- `ARCHITECTURE.md` still called PDFium, qpdf and SQLite "candidates"
  after their ADRs. It now gives each layer's status, and ownership between
  the layers (#9).
- ADR-0005 (flutter_rust_bridge) was still "Proposed", although every bridge
  API is built on it. It is accepted on the PW-009 evidence.
- `THREAT_MODEL.md` was the initial model from before the spikes. It is
  refreshed (#8).
- `THIRD_PARTY_LICENSES.md` said no engine was selected, and had no SQLite
  section or record of rejected engines (#7).
- `ROADMAP.md`'s M0 checklist was unticked although most items are done.
- There was no written ADR process for invariant changes. It is now
  `docs/adr/README.md`, and the enforcement map is
  `INVARIANT_ENFORCEMENT.md` (#5).

No contradictions were found between the invariants, the vision and the
architecture.

## Decisions still open

1. **Second-maintainer confirmations.** `GOVERNANCE.md` requires both
   maintainers for licensing and invariant changes. The Apache-2.0 review
   (#6) awaits the second maintainer.
2. **Review practice so far.** `ENGINEERING_STANDARDS.md` says no one merges
   their own pull request. Feasibility and feature work from 2026-11-28 to
   2026-12-09 was merged with an administrator bypass of the "Protect main"
   ruleset, at the maintainer's direction. Decide whether to remove the
   bypass now, and whether any of those changes need a second review after
   the fact.
3. **First release scope.** Proposed: 0.1.0, Android only, as a pre-release on
   GitHub with every tool the app has today (`releases/0.1.0.md`). Decided when
   the other maintainer approves the pull request that adds it.
4. **OCR containment.** Run Tesseract in the isolated service on Android
   (PW-015). Decide what iOS does without one: ship without OCR, or accept
   in-process OCR on pre-rendered pixels with its residual risk recorded.
5. **Language packs.** Which OCR languages ship, and whether more can be
   downloaded at the user's explicit request (invariant 7 allows no
   automatic fetch).
6. **Office conversions.** LibreOffice was not adopted (PW-013). A
   contributor will build and measure it; the plan and what the decision
   needs are in `LIBREOFFICE_HANDOFF.md`.
7. **Release signing and pipeline.** Android is designed in
   `RELEASE_CHECKLIST.md`: built and checked by a script, signed offline by one
   maintainer. Google Play and iOS are open.
8. **iOS checks on a Mac.**
   - PDFium in the app (#91).
   - The system SQLite on iOS 17.
   - Timing for OCR and scan correction.
