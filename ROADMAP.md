# Roadmap

The authoritative product strategy is viewer-and-converter-first. Full Office
editing is deferred until after 1.0.

## M0 - Technical feasibility

Status as of 2026-12-09. The decisions are in `docs/adr/`, and the evidence in
`docs/feasibility/`.

- [x] Generate and validate the Flutter Android/iOS workspace.
- [x] Validate the Flutter-Rust bridge on Android and iOS (PW-009, ADR-0005).
- [ ] Prototype PDFium rendering on both platforms. This is done on Android
      (PW-010, isolated service PW-035, viewer #90). The iOS app is still
      to come (#91), so the item stays open.
- [x] Prototype qpdf operations and packaging (PW-012, ADR-0008, isolated
      service PW-044).
- [x] Investigate LibreOffice conversion feasibility separately for
      Android/iOS: not adopted (PW-013, PW-014).
- [x] Prototype Tesseract OCR and language-pack handling (PW-015). It must run
      in the isolated service before it ships.
- [x] Prototype scan correction with OpenCV/native/Rust options (PW-016):
      safe Rust, with a real-photo corpus still to come.
- [x] Validate SQLite/FTS and the isolated temporary-workspace model
      (PW-017, ADR-0006, ADR-0004).
- [ ] Measure binary size, memory, startup, and large-file behavior. Size is
      measured on Android (PW-010, #69) and memory for PDFium, OCR and scans.
      Startup and iOS are still open.
- [x] Complete exact-build license/distribution review
      (`THIRD_PARTY_LICENSES.md`, #7).

## Product phases

0. Constitution and build guardrails.
1. Core app, files, and safe processing.
2. Universal viewer.
3. Universal converter.
4. PDF viewer and toolbox.
5. Mobile scanner.
6. Offline OCR.
7. Privacy center and sanitization.
8. Security inspector.
9. Sensitive-data detection and true redaction.
10. Signatures and forms.
11. Batch engine and workflows.
12. Local search and file intelligence.
13. Accessibility, localization, and mobile UX.
14. Security hardening and release engineering.
15. PaperWarden 1.0 release gate.

See the source product roadmap for detailed outcomes and acceptance gates.

