# Architecture decision records

An ADR records a decision that is hard to reverse or that other work depends
on: a layer's technology, an engine, a data or isolation model, a change to a
product invariant.

## When one is needed

- Before implementing an architecture change (`ENGINEERING_STANDARDS.md`).
- Before adopting a processing engine or a native library that handles
  attacker-controlled content.
- **To change, add or remove a product invariant.** The ADR states the
  invariant's old and new text and why. It needs agreement from both
  maintainers, recorded in the pull request (`GOVERNANCE.md`), and the pull
  request must change `PRODUCT_INVARIANTS.md`, the ADR and, where an invariant
  is enforced automatically, its check (`docs/project/INVARIANT_ENFORCEMENT.md`)
  together.

A feasibility study (`docs/feasibility/`) gathers the evidence first. An ADR
follows when the evidence supports a decision, and not before.

## Format

File `NNNN-short-title.md`, numbered in order, with:

```text
# ADR-NNNN: Title

**Status:** Proposed | Accepted | Superseded by ADR-MMMM
**Date:** YYYY-MM-DD
**Deciders:** PaperWarden maintainers

## Context
## Decision
## Consequences
```

## Lifecycle

- **Proposed:** opened in a pull request for review.
- **Accepted:** merged after the review `GOVERNANCE.md` requires.
- **Amended:** a later decision that refines an accepted ADR without
  reversing it is added to that ADR as a dated "Amendment" section, as for
  ADR-0006 (2026-11-30). It is reviewed the same way.
- **Superseded:** a reversal gets a new ADR. The old one keeps its text and
  its status names the new one.

An accepted ADR is never rewritten silently. Factual updates, such as a
dependency version that the ADR anticipated, may be edited in place, and the
pull request must say so.

## Index

| ADR | Decision | Status |
| --- | --- | --- |
| [0001](0001-use-flutter-for-mobile-ui.md) | Flutter for the mobile UI | Accepted |
| [0002](0002-use-rust-processing-core.md) | Rust processing core | Accepted |
| [0003](0003-no-production-backend.md) | No production backend | Accepted |
| [0004](0004-use-isolated-job-workspaces.md) | Isolated job workspaces | Accepted |
| [0005](0005-use-flutter-rust-bridge.md) | flutter_rust_bridge | Accepted |
| [0006](0006-use-sqlite-for-local-data.md) | SQLite with contentless FTS5; system SQLite on iOS | Accepted, amended |
| [0007](0007-use-pdfium-for-pdf-rendering.md) | PDFium for rendering, isolated on Android | Accepted, amended |
| [0008](0008-use-qpdf-for-pdf-structure.md) | qpdf for PDF structure tools | Accepted, amended |
| [0009](0009-remember-documents-by-reference.md) | Remember documents by reference, never copies | Proposed |
| [0010](0010-keep-qpdf-tools-off-on-ios.md) | The qpdf tools stay off on iOS for now | Accepted |
