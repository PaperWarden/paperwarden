# PW-016: Scan correction options

**Issue:** #19  
**Date:** 2026-11-30  
**Result:** Use safe Rust. No dependency is needed. The prototype,
`core/crates/scan`, has no dependencies and under 600 lines with its documentation. It finds
the page in a photo, undoes the perspective, removes the remaining tilt and
evens out the lighting:
- page corners within 6 to 13 px on 1700 x 2300 photos;
- tilt to within 0.1°;
- a 12-megapixel photo in 0.7 to 0.9 s on the Android emulator;
- about 54 KB of code.

OpenCV would add megabytes of C++ attack surface. The platforms' own scanners
are either Google Play services (Android) or iOS only. Both options are
compared below. The photos tested are synthetic; real-photo quality is the
open question.  
**Decision record:** none yet. An ADR should follow the real-photo corpus
(follow-ups).  
**Evidence:** `docs/feasibility/evidence/PW-016/`

## The options

| | Safe Rust, written here (`paperwarden-scan`) | `imageproc` 0.27 (Rust) | OpenCV 4 (C++) | Platform scanners |
| --- | --- | --- | --- | --- |
| Edge or page detection | Otsu threshold, then the largest bright region, then its diagonal extremes | Canny, contours, Hough | Canny, contours, `approxPolyDP` | Android: ML Kit Document Scanner. iOS: VisionKit `VNDocumentCameraViewController` |
| Perspective | own homography and bilinear warp | `Projection` | `warpPerspective` | built in |
| Deskew | projection profile | Hough lines, or by hand | Hough or `minAreaRect` | built in |
| Enhancement | divide by local paper brightness, then stretch | thresholds, filters | CLAHE, adaptive threshold | built in |
| Added size (arm64) | **about 54 KB** (measured) | not built; it pulls in 30 crates (below) | a few MB stripped for `core` plus `imgproc` (third-party reports); 10 MB or more for the SDK's `libopencv_java4.so` | Android: about 300 KB app impact, but the module is downloaded by Play services. iOS: none |
| Memory safety | safe Rust; no `unsafe` | safe Rust | C++, which parses images only if its codecs are linked | system code |
| Licence | Apache-2.0 (PaperWarden's own) | MIT, plus 30 crates to review | Apache-2.0 (OpenCV 4.5 and later) | proprietary system components |
| Offline, no account | yes | yes | yes | Android: needs Google Play services and a one-time model download. iOS: yes |
| Same on both platforms | yes | yes | yes | no |
| Control over the output | full | full | full | Android: little. iOS: none (the system UI does everything) |

Notes:

- **`imageproc`** with no default features still resolves 30 crates. They
  include `nalgebra`, `simba`, `wide`, `rand` and `rand_distr`, and four
  versions of `glam`. Each would need inventorying and auditing for a handful
  of algorithms that fit in a few hundred lines. It was tried and dropped.
- **OpenCV** is the most capable option: learned edge detectors, robust
  contours, and CLAHE. But a minimal `core` plus `imgproc` build is
  megabytes per ABI of C++ to build and patch. Third-party reports put it at
  "a few MB" stripped; it was not measured here. It brings nothing the
  synthetic cases needed.
- **ML Kit Document Scanner** runs on device. Its scanning UI and models
  come from Google Play services, downloaded on first use, and it needs
  1.7 GB of RAM. That conflicts with "no required account or backend" on
  devices without Play services, so it cannot be the only path.
  **VisionKit** is on-device and offline, but iOS only. Its scanner UI
  cannot be customised, and only images come back.

## What was built

`core/crates/scan` (`paperwarden-scan`) has no dependencies. Only
`paperwarden-ocr` is used, as a test dependency, to measure the effect on
recognition. The steps:

1. **`find_page`:** downscale to 640 px, blur, take Otsu's threshold, find the
   largest 4-connected bright region, and take its extreme points along the
   diagonals. The page must cover a tenth of the frame and be at least 25
   grey levels brighter than the rest. A page that fills the frame, as from a
   flatbed scanner, gives the image's own corners.
2. **`rectify`:** a homography from the four corners to a rectangle as large
   as the page's longer edges, solved by an 8 x 8 Gauss-Jordan elimination,
   with bilinear sampling.
3. **`skew_angle` and `rotate`:** the angle in ±10° at which dark pixels
   form the sharpest row profile. It searches in coarse 0.5° steps, then fine
   0.05° steps, on a copy at most 1200 px wide.
4. **`enhance`:** each pixel is divided by the brightest pixel of its 32 x 32
   block, smoothed and interpolated. Then the darkest 1 % is stretched to
   black.

Every input and output is bounded to 50 million pixels before any work. Each
step is linear in the image size and holds at most a few image-sized buffers.
`project`, the inverse of `rectify`, makes the test photos.

## Results

**Synthetic photos** (`tests/scan.rs`, Windows, debug build):
- Eight copies of the corpus OCR line at about 11 pt make an A4 page at
  150 ppi.
- The page is placed into a photo by a known perspective. Some cases also get
  a lighting gradient that halves the brightness, and noise.

| Case | Corner error | Skew found | Tesseract CER: raw photo, then corrected |
| --- | --- | --- | --- |
| Perspective, even light | 6.3 px | 0.0° | 0, then 0 |
| Perspective, shadow and noise | 12.6 px | 0.0° | 0, then 0 |
| Steep perspective, dim | 8.5 px | 0.0° | 0.004, then 0 |
| Flat scan turned 4° | (whole frame) | 4.1° | 0, then 0 |

Corner errors are 0.3 % to 0.5 % of the photo's diagonal. Tesseract read
these clean synthetic photos almost perfectly even without correction. The
value of correction here is the output: a flat, upright, evenly lit page to
save as the document, not a gain in recognition. Real photos, with blur,
JPEG artefacts, curled pages and busy backgrounds, are where correction
should matter for OCR too, and they are not tested yet (finding 1).

**Release build on the emulator** (`examples/scan_probe`):
- A synthetic 3000 x 4000 photo of a 200 ppi A4 page, corrected in 0.68 to
  0.92 s over three runs.
- Steps: find 40 ms, rectify 220 ms, skew 110 to 125 ms, enhance 300 to
  530 ms.
- Corners within 11.3 px. Peak memory 41 MB, including the 12 MB photo and
  the 7.6 MB page.
- Single-threaded; phone CPUs will be slower than the emulator's host.

**Size** (arm64, release, stripped): the probe is 382,368 bytes, against
328,672 for a plain Rust binary built the same way. The pipeline adds about
54 KB.

## Findings

1. **Real photos are the open question.** The detector assumes a page
   brighter than its background. That covers the common case of paper on a
   desk, but it fails on white paper on a white table, and a busy background
   with a bright region bigger than the page can win. Photos also bring blur,
   JPEG noise and curled pages, which no synthetic case has. A
   real-photo corpus, with licence and provenance like the rest of the
   corpus, has to come before a decision. Edge-based detection (gradient
   magnitude and line fitting) is the next step if brightness alone falls
   short. It is still a few hundred lines of safe Rust.
2. **Correction helps the document more than OCR.** On clean print,
   Tesseract's own binarisation and layout analysis tolerate perspective and
   shadow. The flat, even page is what users keep.
3. **No new attack surface.** The pipeline reads only decoded pixels and
   runs in safe Rust with bounded buffers. Image decoding stays separate:
   PNG in safe Rust (PW-015). JPEG, which phone cameras produce, needs a
   decoder choice of its own.
4. **Platform scanners can be an optional extra, never the only path.**
   VisionKit on iOS could be offered alongside, with the same Rust correction
   on Android. But two different scanners would give different results on
   each platform, which the cross-platform design avoids.

## Shipped (#117)

The Scan tool runs this pipeline in the isolated service, one photo per job:
`paperwarden_scan::service::serve`, via the bridge's `scan_photo`. Photos are
decoded in safe Rust (PNG and JPEG, from PW-015's decoders) and capped at
4096 px a side. Three steps were added on the way:

- **True proportions.** A page tilted away from the camera is foreshortened,
  so its edge lengths understate its depth (an A4 page read 1 : 1.16 in a
  test photo). `page_aspect` estimates the real proportions from the corners
  with a pinhole camera model (Zhang and He, 2007), measuring the focal
  length when it can and otherwise assuming a phone's main camera. Because
  cropped photos and other lenses break those assumptions, the estimate is
  only used to recognise A-series, Letter or Legal paper within 6%; anything
  else keeps its edge lengths. The pixel count stays what the edges give.
- **Trim.** 2% of each side is cut after the lighting is evened out, so
  slivers of desk left by slightly-off corners neither show nor skew the
  lighting estimate (the steep, dim case went from 89% to 97% white).
- **Whitening and a one-page PDF.** The paper is scaled to white, and the
  page is written as an 8-bit grey image in a one-page PDF (Flate, PNG Up
  predictor; the long side is A4 length). The four test cases save at 47 to
  193 KB, against 1.6 to 2 MB for an unwhitened noisy page.

A 12-megapixel JPEG takes about 5 seconds on the x86-64 emulator.

## Follow-ups

- A real-photo corpus: phone photos of printed test pages on varied
  backgrounds, lighting and angles, with ground-truth corners. Then the same
  measurements on it.
- Edge-based page detection if real photos need it. Curled-page dewarping is
  out of scope for a first scanner.
- Timing on arm64 phone hardware and on iOS (with #91's Mac work).

## Reproducing

```sh
python scripts/fetch_tesseract.py      # only for the OCR comparison
cd core
cargo test -p paperwarden-scan -- --include-ignored --nocapture
```

For the emulator, build `--release --example scan_probe` for
`x86_64-linux-android` with the NDK's clang (as in PW-015), push it with adb,
and run it. It takes no arguments.

## Sources

- OpenCV size: OpenCV forum and LearnOpenCV reports on Android build sizes
  (third-party; not measured here).
- ML Kit Document Scanner: developers.google.com/ml-kit/vision/doc-scanner,
  and the Android Developers blog post of February 2024.
- VisionKit: developer.apple.com documentation for
  `VNDocumentCameraViewController`, and Apple developer forums on
  customisation.
