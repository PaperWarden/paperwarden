# Testing the iOS app on a Mac

Written 2026-12-25. The branch `test/mac` is `main` plus every open pull
request, so there is one thing to build:

- the feature stack: #126, #130 to #136, #138
- #113, PDFium in the iOS app (work A of `MAC_HANDOFF.md`, so skip that part)
- three fixes: #140, #141, #142
- three more from the first Mac test: #144 (Apple's Python), #145 (App Lock
  text) and #146 (zoom)

It is for testing only. **Do not merge it.** The pull requests above are
reviewed and merged on their own.

It was put together on Windows. The first round (2026-12-24) passed on an iOS
27.1 simulator, except for zoom, which did not exist yet.

**Second round, after the first test:** only these are new.

1. Run `scripts/make_pdfium_xcframework.sh` with Apple's own Python, without
   the workaround. Remove `third_party/pdfium` first, so that it downloads.
2. Run the automatic test (section 2) again. It now also checks zoom.
3. In `many-pages-200.pdf`: pinch, tap twice, use the two zoom buttons, and
   drag sideways. The text gets sharp a moment after you stop.
4. App Lock: Settings no longer mentions screenshots, and the lock screen says
   to delete PaperWarden and install it again.

## 1. Set up

You need Xcode with an iOS simulator, Rust, Flutter **3.47.2** and CocoaPods.
`MAC_HANDOFF.md`, section 2, has the install commands. Then, in the
repository:

```sh
git fetch origin
git switch test/mac
rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
flutter --version                    # must say 3.47.2
scripts/make_pdfium_xcframework.sh   # downloads PDFium and checks its SHA-256
cd apps/mobile
flutter pub get
open -a Simulator                    # start an iPhone
flutter devices                      # copy the simulator's id
```

Do not skip `make_pdfium_xcframework.sh`. Without it the app still builds, but
every PDF says "PaperWarden couldn't show this file".

## 2. Automatic test (do this first)

In `apps/mobile`:

```sh
flutter test integration_test/viewer_test.dart -d <simulator id> \
  --dart-define=PW_CORPUS="$(cd ../.. && pwd)/tests/corpus"
```

It opens all 23 sample PDFs in the app and must end with every test passed.
If it fails, keep the whole output and send it.

## 3. Test by hand

```sh
flutter run -d <simulator id>
```

Drag these from `tests/corpus` onto the simulator to put them in Files:
`valid/pdf/one-page.pdf`, `valid/pdf/many-pages-200.pdf`,
`security/pdf/javascript-openaction.pdf`, `malformed/truncated.pdf`.

| # | Do this | Should happen |
| --- | --- | --- |
| 1 | Start the app | It opens with no crash or blank screen |
| 2 | Files, Open a PDF, `one-page.pdf` | The page shows "PaperWarden corpus" |
| 3 | Open `many-pages-200.pdf`, scroll fast, zoom | Pages keep appearing; note if it is slow or crashes |
| 4 | Open `javascript-openaction.pdf` | It opens and says some content was not run |
| 5 | Open `truncated.pdf` | It is refused with a message, no crash |
| 6 | Open the picker, then cancel | Back in the app, nothing broken |
| 7 | Settings: theme Dark, quit the app fully, start it again | Still dark |
| 8 | Settings, Backup, Export settings, save to Files | The file is in Files |
| 9 | Theme Light, then Import settings with that file | The preview shows Light → Dark, and Import applies it |
| 10 | Settings: turn on App Lock with a PIN, quit fully, start again | It asks for the PIN; a wrong one is refused. Turn it off again after |
| 11 | Open every tool once and go back | No crash |

## 4. Known not to work on iOS yet

These need iOS code that has not been written, so an "unavailable" or
"Something went wrong" message is expected. **A crash or a freeze is not**, so
please report those.

- Every tool that makes or changes a file: Merge, Rotate, Extract, passwords,
  Compress, Organize, Sign, Redact, Fill in form, Privacy's clean copy,
  Images to PDF, Convert, Scan, Recognize text and Batch.
- Finding words in the viewer.
- Remembered files on Home and in Files: the list stays empty.
- Face ID, and hiding the app in the app switcher. The PIN works without them.
- Picking anything but a PDF, for example in Security check.

## 5. Send back

- Mac model, macOS, Xcode and simulator (iPhone and iOS) versions.
- Whether the test in section 2 passed, with its output if not.
- For section 3: the numbers that failed, with a screenshot and what the
  `flutter run` window printed.

Put it in a comment on the `test/mac` pull request. Use only the sample files,
never private documents. Do not fix things on `test/mac`: a fix goes on the
branch of the pull request it belongs to.

A real iPhone is optional. It needs signing with an Apple ID in Xcode; do not
commit the signing changes.

## 6. After the test

1. If 1 to 6 and the automatic test pass, review and merge **#140** first
   (its last commit also repairs the failing `qpdf-ios` check on `main`), then
   **#141** and **#113**.
2. The feature stack goes in from the bottom: #126, #130, #131, #132, #133
   with #142, #134, #135, #136, #138. Each needs a review by the maintainer
   who did not write it.
3. Expect small conflicts in `CHANGELOG.md` and the generated `frb_generated`
   files; run `flutter_rust_bridge_codegen generate` for those. In `ios.yml`
   the finished stack with #113 needs **7** PDFium tests and **27** qpdf tests,
   as on this branch.
4. Then close `test/mac` and delete it.
