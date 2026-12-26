# Fuzzing

Fuzz targets live in `/fuzz` (cargo-fuzz, libFuzzer). Each one checks
properties of the result, not only that the code does not crash, so a target
fails when a rule is broken, not just on a panic.

## Targets

| Target | Code under test | Properties checked |
| --- | --- | --- |
| `job_id` | `JobId::new` | Accepted IDs are non-empty ASCII alphanumerics and hyphens, unchanged, and form exactly one plain path component inside a workspace name. |
| `archive_entry_path` | `archive::EntryPath::parse` and `parse_cp437` | For UTF-8 and legacy CP437 names alike: accepted names respect every length and depth bound; each component is a plain name with no separator, `:`, control character, text-direction control or `.`/`..`; joined to a directory the path stays inside it on the platform's own path rules; re-parsing the canonical form gives the same result; ASCII names mean the same in both encodings. |
| `magic_bytes` | `validation::MagicBytes` | Never panics on any header or offset, including offsets near `usize::MAX`, and accepts exactly the inputs that carry the signature. |
| `job_pipeline` | `JobRunner`, staging, limits, verification, export, cleanup | For any input file and any stub-engine behaviour (copy, no output, oversized output, engine error, cancellation, wrong output): invalid input never becomes exportable, export refuses to overwrite the original, an exported file holds exactly the verified output, the original is never modified, and no workspace remains afterwards. |
| `store_search` | `paperwarden_store::Store::search`, `index_document`, `remove_document` | Any query is accepted as literal text and never errors, any text can be indexed and removed, and an unrelated indexed document stays findable. |
| `backup_parse` | `paperwarden_store::parse_backup`, `Store::import_changes`, `apply_backup`, `export_backup` | Any bytes are refused with a typed error or give a backup the store accepts in full. An accepted backup survives apply, export and parse unchanged, and importing it again changes nothing. |
| `pdf_scan` | `paperwarden_pdf_scan::scan`, with the default limits and with tight ones | Any input finishes without panicking, gives the same answer twice, reports no more objects or decoded bytes than its limits allow, and stops at the first checkpoint that asks it to. |
| `file_inspect` | `paperwarden_inspect::inspect`, with the end of the input as the file name | Never panics; gives the same answer twice; reports each finding once, in order, with few and short details. |
| `transform_spec` | `paperwarden_qpdf::Transform::decode`, which the isolated Android service runs on bytes from the app (#80) | Never panics; accepts nothing over 4 KiB; whatever it accepts encodes back to exactly the same bytes, so each encoding has one meaning and no trailing data. |
| `qpdf_transform` | qpdf itself, through `transform_bytes` and `merge_bytes` (ADR-0008), built from the fetched sources with coverage instrumentation | With PaperWarden's `LIMITS` in effect (checked on the first run), any input ends in a typed error or a result qpdf reads again with the same page count; extracting page 1 gives one page, rotating keeps every page, and merging the input with its rewrite gives twice the pages. qpdf's loggers discard everything, so nothing is printed. |

The targets were checked against planted bugs: removing the backslash rule from
`EntryPath` made `archive_entry_path` fail within about 1,500 runs without
seeds, making export overwrite existing files made `job_pipeline` fail on
its seeds, and letting NUL through to an FTS5 query made `store_search` fail
within about 40 runs without seeds. For qpdf (#81): letting
`Transform::decode` accept trailing bytes made `transform_spec` fail at once,
and reporting one page too many for a repaired document made `qpdf_transform`
fail within its seeds.

## Not covered yet

The issue also names metadata, document containers and PDF boundaries. No code
parses those yet; their fuzz targets are added with the engines that parse them
(PDFium, the archive engine). A target with nothing real to call would only
give false assurance.

Other limits:

- `job_pipeline` uses a stub engine, so it tests the lifecycle around engines,
  not an engine itself. It never panics on purpose, because libFuzzer aborts on
  any panic; panic recovery is covered by `core/tests/job_runner.rs`.
- Fuzzing finds bugs within the time it runs. A clean run is evidence, not
  proof.

## Running

CI (`.github/workflows/fuzz.yml`) runs every target from its seeds, for 60
seconds on pull requests that touch the core or `/fuzz` and for 10 minutes
weekly, with a 2 GB memory limit and a 10-second per-input timeout. A crashing
input is uploaded as a workflow artifact.

Locally, with the pinned nightly toolchain and `cargo install cargo-fuzz
--version 0.13.2 --locked`, run from `core/`:

```sh
cargo +nightly-2026-08-26 fuzz run --fuzz-dir ../fuzz archive_entry_path \
  ../fuzz/corpus/archive_entry_path ../fuzz/seeds/archive_entry_path -- -max_total_time=60
```

`qpdf_transform` needs the qpdf sources (`python scripts/fetch_qpdf.py`) and
refuses to run without them. For coverage of qpdf itself, build with clang and
`PAPERWARDEN_QPDF_CFLAGS=-fsanitize=fuzzer-no-link`, as CI does; without it
the properties are still checked, but the fuzzer is guided only by the Rust
around qpdf (on Windows, about 50 runs a second).

On Windows, put the MSVC AddressSanitizer runtime
(`clang_rt.asan_dynamic-x86_64.dll`, under
`VC\Tools\MSVC\<version>\bin\Hostx64\x64`) on `PATH`. Windows ends the process
on a panic before libFuzzer can save the input, so reproduce crashes on Linux
or from the CI artifact.

## When a target fails

1. Download the `fuzz-crash-<target>` artifact and reproduce it with
   `cargo fuzz run --fuzz-dir ../fuzz <target> <crash-file>`.
2. Fix the code, never the property (`PRODUCT_INVARIANTS.md` 14).
3. Add the input to `fuzz/seeds/<target>/` and a unit test for it, so the case
   stays covered.
