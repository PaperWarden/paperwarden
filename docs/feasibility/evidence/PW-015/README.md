# PW-015 evidence

Produced on 2026-11-30 with Tesseract 5.5.5, Leptonica 1.87.0, zlib 1.3.2 and
the tessdata_fast 4.1.0 `eng` model, from the sources and model that
`scripts/fetch_tesseract.py` verifies.

- `windows-x64-tests.jsonl`: `cargo test -p paperwarden-ocr -- --include-ignored
  --nocapture` on Windows 11, MSVC, debug build.
- `android-x64-emulator-tests.jsonl`: the same tests on the
  `PaperWarden_API_35` emulator (Android 15, x86_64), debug build, run with
  `adb shell`.
- `android-x64-emulator-release-probe.jsonl`: `examples/ocr_probe`, release
  build, on the same emulator. The `page-a4-*` images are generated A4 pages
  (seven lines of 11 pt Times; Pillow with a Windows system font). They are
  not committed because of the font. `exact` means the normalised text
  matched the generated text word for word.

`cer` is the character error rate against `tests/corpus/ocr/printed-line.txt`.
`ms` is wall-clock time. `peak_rss_kib` is `VmHWM`.

To reproduce, see "Reproducing" in `../../PW-015-tesseract-ocr.md`.
