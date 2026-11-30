# PW-016 evidence

Produced on 2026-11-30.

- `windows-x64-tests.jsonl`: `cargo test -p paperwarden-scan --test scan --
  --include-ignored --nocapture` on Windows 11, MSVC, debug build. The photos
  are synthetic. Eight copies of the corpus line `tests/corpus/ocr/printed-line.png`
  at half size (24 px capitals, about 11 pt at 150 ppi) make an A4 page,
  which is placed into a photo by a known perspective, with an uneven-light
  gradient and noise where named. The first four lines give how far the
  found corners are from the true ones. The last four give Tesseract's
  character error rate on the raw photo and on the corrected page.
  `correct_ms` and `ms` are debug-build times.
- `android-x64-emulator-release-probe.jsonl`: `examples/scan_probe`, release
  build, three runs on the `PaperWarden_API_35` emulator (Android 15,
  x86_64). The probe corrects a synthetic 3000 x 4000 photo of a 200 ppi A4
  page, timing each step. `peak_rss_kib` is `VmHWM` and includes the 12 MB
  photo and the 7.6 MB page.

To reproduce, see "Reproducing" in `../../PW-016-scan-correction.md`.
