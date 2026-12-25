# How each product invariant is enforced

Reviewed 2026-12-09 for #5. "CI" means a check that fails a pull request;
"tests" means tests that run in CI; "review" means it rests on code review
and `GOVERNANCE.md`. A change to an invariant updates this table in the same
pull request (`docs/adr/README.md`).

| # | Invariant (short) | Enforced by | Gap |
| --- | --- | --- | --- |
| 1 | No required backend, account, cloud or Internet | CI: `scripts/check_invariants.py` scans app, Kotlin, Swift and Rust sources for network APIs and iOS network entitlements, and denies network, ads and telemetry packages. ADR-0003. | None automatable beyond the scan. |
| 2 | No paid API or cloud AI for core functions | CI: the same package denylist (cloud AI SDKs among them). | Review for HTTP calls to such services, already blocked by the network scan. |
| 3 | No ads, subscriptions, analytics or telemetry | CI: package denylist (ads, analytics, crash reporting, in-app purchases). | None. |
| 4 | Never uploads documents, names, text or metadata | CI: no `INTERNET` permission in the production manifest, checked on the source and the merged release manifest; network-API scan. iOS: privacy manifest declares no collected data, checked against the built app (`check_privacy_manifest.py`). | iOS has no permission to deny. The network-API scan is the control there. |
| 5 | Android never requests `INTERNET` for 1.0 | CI: source manifest, merged release manifest, and the render service's manifest (`check_render_service.py`). | None. |
| 6 | Active content is never executed | Tests: PDFium is a non-V8, non-XFA build (`fetch_pdfium.py` refuses others); the pre-check flags JavaScript, Launch, URI, SubmitForm, embedded files and media (`pdf-scan` tests, `hostile.rs`, corpus); qpdf never runs content. Fuzz: `pdf_scan`. | No engine for Office or other formats yet; each needs its own control before it ships. |
| 7 | Remote resources never fetched automatically | CI: network-API scan; PDFium and qpdf builds have no network code paths used by PaperWarden. Tests: the corpus's URI and remote-link fixtures render without fetching. | Covered for PDF only so far. |
| 8 | Originals never silently overwritten | Tests: `core/tests/job_runner.rs` (`export_never_overwrites_an_existing_file_or_the_original`); the render and transform bridges refuse an existing destination; the picker copies the original and never writes it (#89). | None for PDF. Each new export path must keep the rule. |
| 9 | Isolated workspace per job, cleaned on every path | Tests: `core/tests/job_lifecycle.rs`, `job_runner.rs` and `cancellation.rs` (success, failure, cancellation, stale recovery); device tests check no workspace is left after the viewer closes (#90). Fuzz: `job_pipeline`. | None. |
| 10 | Validate by structure and magic bytes, not names | Tests: `input_with_wrong_magic_bytes_is_rejected_despite_its_name`; the PDF pre-check parses structure. Fuzz: `magic_bytes`. | None. |
| 11 | Archive extraction blocks traversal, links, nesting, bombs | Tests: `core/src/archive.rs` (escaping and disguising names, size and depth bounds). Fuzz: `archive_entry_path`. | Path and bound rules exist; no archive extraction is built yet. It must use these rules when it is. |
| 12 | No format advertised before its corpus passes | CI: `scripts/check_corpus.py` checks the corpus; `SUPPORTED_FORMATS.md` advertises nothing yet (every row `Research`). | Advertising is a documentation change: review must check `SUPPORTED_FORMATS.md` against corpus evidence. |
| 13 | Redaction complete only when content is gone | Redact (#125) replaces each marked page with a picture of it, boxes burnt in, and drops what could repeat its content (properties, XMP, structure tree, XFA, the page's fields). The page's comments and fields and the structure elements are emptied, not only unlinked, so a bookmark, action or reply elsewhere cannot keep them in the file. The isolated service writes the copy only if PDFium finds no text left on those pages (`service::redacted`). `a_redacted_page_keeps_nothing_of_what_it_had` (qpdf tests) searches raw and inflated bytes for a word hidden eight ways, and `what_a_redacted_page_had_is_gone_even_if_something_else_points_at_it` for what the rest of the document still refers to; `redaction leaves no text to extract or search on its pages` (device) extracts text with the real PDFium. | Find text to redact suggests boxes from the page's text; `finds_cover_the_text_as_it_is_shown` (real PDFium) checks that they cover what is drawn. Text drawn as vector paths or in images on unmarked pages is not looked for, and the screen says so. |
| 14 | Security checks fixed, not weakened to pass CI | CI: `check_invariants.py` requires the gate workflows and their commands to exist; review under `GOVERNANCE.md` (two maintainers for sensitive areas). | Rests on review by nature. |

## Not automatable, by design

Invariants 2, 12, 13 and 14 depend on judgement as much as on code. They
are listed in `GOVERNANCE.md`'s sensitive areas, which require the other
maintainer's review.
