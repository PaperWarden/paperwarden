# Mac handoff: the iOS work

Written 2026-12-09, updated 2026-12-23, for a Claude session on a Mac that has just cloned this
repository. Read this whole file first. Everything else was finished on a
Windows laptop. What is left needs Xcode and an iOS simulator.

## 1. What to finish

| # | Work | Done when |
| --- | --- | --- |
| A | **#91**: PDFium in the iOS app, rendering in process behind the pre-check (ADR-0007) | The viewer opens and renders PDFs on the iOS simulator. The viewer's corpus test passes there, in CI too. The app-size increase is recorded. |
| B | Check the iOS code nobody has run yet | The Files picker (#89), settings backup save and open (#64), the settings database location, and the theme surviving a restart are confirmed on the simulator, or fixed. |
| C | **#69** (viewer parent) | Closes when A is merged. |
| D | Optional: system SQLite on iOS 17 | The store's tests pass on an iOS 17 simulator (see 5.4; this needs a large download). |

Out of scope on the Mac: OCR, scan correction, qpdf on iOS and LibreOffice. Do
not fetch Tesseract. Merge PDFs, the PDF tools (#115), Recognize text (#116),
Scan (#117), Compress (#118), Images to PDF (#121), Privacy's clean copy (#122), Organize pages (#123), Sign (#124), Redact (#125) and Convert (#126) call
services that exist on Android only; on iOS they report
the engine as unavailable ("Something went wrong"). That is expected for now,
not a bug to fix here. The iOS picker also ignores the `mimeTypes` argument
(#116) and keeps offering PDFs only, and has no `capturePhoto` method (#117),
so Scan's Take photo reports no camera app.

Built since, also on Android only. Each needs a Swift counterpart later; until
then it reports itself unavailable or does nothing:

| Feature | What iOS lacks |
| --- | --- |
| Find text to redact (#130), Find in the viewer (#134), Fill in form (#135) | The service calls above. All run in the isolated service on Android |
| Security check (#131) | A picker for any file type. The check itself is Rust and needs no service |
| App Lock (#132) | The channel for the fingerprint or face prompt, and hiding the screen in the app switcher. The PIN itself is Rust |
| Files library (#133) | The `dev.paperwarden/library` channel. Use security-scoped bookmarks (ADR-0009) |
| Batch (#136) | `pickPdfs` (several files at once) and `saveAll` (save into a folder) |

## 2. Install only this

| Tool | How | Why |
| --- | --- | --- |
| Xcode | App Store. When it asks, install only the **iOS** platform (the newest simulator runtime). Skip watchOS, tvOS and visionOS. | Building and the simulator |
| Command-line tools | `xcode-select --install` if `xcode-select -p` fails | git, clang |
| Rust | `curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \| sh -s -- --default-toolchain none -y` | `rust-toolchain.toml` pins 1.98.0 and installs it on first use |
| Rust iOS targets | `rustup target add aarch64-apple-ios aarch64-apple-ios-sim` (run inside the repo, so they go to the pinned toolchain) | Device and simulator builds |
| Flutter **3.47.2** | `git clone --branch 3.47.2 --depth 1 https://github.com/flutter/flutter.git ~/flutter`, then add `~/flutter/bin` to `PATH`. Check that `git -C ~/flutter rev-parse HEAD` is `d3b14c876900e553bc736ca19295fc09e3853e8e`. | Pinned in `.github/scripts/setup_flutter.sh` |
| CocoaPods | `brew install cocoapods`, or `sudo gem install cocoapods` without Homebrew | The Rust bridge plugin builds through a podspec |
| `gh` (optional) | `brew install gh`, then `gh auth login` | Opening and merging PRs from the terminal |
| `flutter_rust_bridge_codegen` 2.13.0 | `cargo install flutter_rust_bridge_codegen --version 2.13.0 --locked` | Only if you change `core/crates/bridge/src/api` (you will, for A) |

Do **not** install Android Studio, the Android SDK, Docker or Homebrew Python.
The system `python3` is enough for the repository scripts.

Run `flutter doctor` and fix only the Xcode and CocoaPods lines; ignore the
Android ones. Then run `cd apps/mobile && flutter pub get`.

## 3. Rules of this repository (summary)

The full rules are in `PRODUCT_INVARIANTS.md`, `ARCHITECTURE.md`
("Who owns what"), `ENGINEERING_STANDARDS.md` and `docs/adr/`. The ones that
matter here:

- Documents are hostile input. **Rust owns** validation, limits, workspaces and
  verification. Swift is a thin adapter: it moves bytes and handles, and never
  looks at content.
- There is no network: no network entitlement and no network APIs. CI
  (`scripts/check_invariants.py`) fails on them.
- iOS has no process isolation, so on iOS the Rust pre-check (`checkPdf` and the
  job runner's pre-check) is PDFium's only containment (ADR-0007). Never let
  PDFium see a file that has not passed it.
- iOS uses the **system SQLite**, never a bundled one (ADR-0006 amendment). The
  podspec links `-lsqlite3`.
- Pinned downloads are verified by SHA-256 (`scripts/fetch_pdfium.py`). Never
  commit binaries: `third_party/pdfium/` is git-ignored.
- New dependencies are pre-approved but must be recorded in
  `third_party/dependencies.json` (`python3 scripts/check_licenses.py`).
- Work on a branch, then open a PR. CI must be green. This project has been
  merging with `gh pr merge <n> --squash --admin --match-head-commit <sha>`
  after CI passes. Ask the user before merging if they have not said to.
- Write no attribution lines in commits or PRs.

## 4. Work A: PDFium in the iOS app (#91)

### Current state

- `apps/mobile/lib/documents/viewer_backend.dart` renders through
  `renderPdf(..., engine: renderInService)`. `renderInService`
  (`render_service.dart`) sends the job over the `dev.paperwarden/render`
  channel to Android's isolated service. **iOS has no handler for that
  channel**, so on iOS every render ends as `unavailable` and the viewer shows
  "couldn't show this file".
- The Rust renderer is `core/crates/pdf/src/service.rs`. `serve(library,
  input, output, request)` confines the process first, then calls the private
  `render(...)`, which reads the input bounded, loads PDFium with
  `PdfEngine::load(library)`, renders one page to PPM with the page count and
  text, and writes the answer with `write_rendered`.
- PDFium for iOS is proven (PW-011). `python3 scripts/fetch_pdfium.py
  ios-device-arm64` and `ios-simulator-arm64` give `pdfium.framework` under
  `third_party/pdfium/<platform>/lib/`. It is a dynamic framework with install
  name `@rpath/pdfium.framework/pdfium`, iOS 17 minimum. The `pdfium-ios` job in
  `.github/workflows/ios.yml` already checks and signs it.

### Plan

1. **Rust: render without the Android confinement.**
   - In `core/crates/pdf/src/service.rs`, add
     `pub fn render_in_process(library: &Path, input: File, output: File,
     request: &ServiceRequest) -> ServiceStatus`.
   - It validates the request, then calls `render(...)` with a deadline of
     `Instant::now() + request time limit`. It does **not** call
     `run_confined`: there is no address-space limit and no watchdog, because
     those are process-wide and would hit the app itself.
   - Document why: on iOS, the pre-check and the render bounds are the
     containment (ADR-0007, "iOS residual risk").
   - Add a unit test next to the existing `serve_with` tests.
2. **Bridge:** in `core/crates/bridge/src/api/render.rs`, add
   `pub fn render_in_process(request: EngineRequest, library: String) -> EngineOutcome`.
   - Open `request.input` read-only and `request.output` for writing (it exists
     and is empty).
   - Build the `ServiceRequest` exactly as `service_jni.rs` does from the same
     fields, then call the step-1 function.
   - Map the result to `EngineOutcome { end: Finished, status: status as i32 }`.
   - Run `flutter_rust_bridge_codegen generate` in `apps/mobile` and commit the
     generated files; CI's `bindings` job checks them.
3. **Swift:** in `apps/mobile/ios/Runner/AppDelegate.swift`, register a
   `dev.paperwarden/render` channel with one method, `pdfiumPath`. It returns
   `Bundle.main.privateFrameworksPath + "/pdfium.framework/pdfium"`, or a
   `FlutterError` if the file is missing. Keep it thin, like `BackupFiles`
   there.
4. **Dart:** in `render_service.dart`, add `renderInProcess(EngineRequest)`.
   - It gets the path once from `pdfiumPath`, calls the new bridge function,
     and returns `EngineOutcome(unavailable)` on any channel error.
   - Add `EngineOutcome renderEngine(...)`, which picks `renderInProcess` on
     iOS and `renderInService` elsewhere.
   - Use it in `CoreViewerBackend.render`.
   - Keep Android unchanged.
5. **Packaging: embed and sign the framework.**
   - Add `scripts/make_pdfium_xcframework.sh`. It runs `fetch_pdfium.py` for
     both iOS assets if they are missing, then runs `xcodebuild
     -create-xcframework` with the device and simulator `pdfium.framework` into
     `apps/mobile/rust_builder/ios/Frameworks/pdfium.xcframework`. Git-ignore
     that path.
   - In `apps/mobile/rust_builder/ios/paperwarden_bridge.podspec`, add
     `s.vendored_frameworks = 'Frameworks/pdfium.xcframework'`. CocoaPods then
     embeds and signs it in Runner.
   - Check that `flutter build ios --simulator --no-codesign` puts it in
     `Runner.app/Frameworks/pdfium.framework`.
6. **CI** (`.github/workflows/ios.yml`):
   - In the `ios` job, run the xcframework script before `flutter build ios`.
     The privacy check then covers PDFium in the built app; PDFium's file
     timestamp use is already declared.
   - Add a job that boots a simulator, as `qpdf-ios` does, and runs
     `flutter test integration_test/viewer_test.dart -d <udid>
     --dart-define=PW_CORPUS=$GITHUB_WORKSPACE/tests/corpus`. The simulator
     reads host paths directly, so nothing needs pushing.
   - Do not run `render_service_test.dart` on iOS: it tests Android's isolated
     process.
7. **Measure and record:**
   - Measure the app-size increase with `flutter build ios --release
     --no-codesign`, with and without the framework (`du -sk
     build/ios/iphoneos/Runner.app`), plus the framework's own size.
   - Record the numbers in `docs/feasibility/PW-011-pdfium-ios.md` (new section
     "In the app") and in ADR-0007's Consequences if they differ from 7.0 MB.
8. **Docs:**
   - `CHANGELOG.md` entry.
   - `ROADMAP.md`: tick "Prototype PDFium rendering on both platforms".
   - `ARCHITECTURE.md` "Who owns what": iOS renders in process behind the
     pre-check.
   - Do **not** change `SUPPORTED_FORMATS.md` unless the user asks; PDF stays
     "Research" until a release decision.

### Check on the simulator

```sh
cd apps/mobile
open -a Simulator            # boot any iPhone simulator
flutter test integration_test/viewer_test.dart -d <simulator id> \
  --dart-define=PW_CORPUS="$(cd ../.. && pwd)/tests/corpus"
flutter run -d <simulator id> # then Files tab, then Open a PDF; see work B
```

Expected corpus outcomes are the same as on Android (`viewer_test.dart`
prints one JSON line per fixture):

- `accept` renders;
- `repair` shows the damaged-file warning;
- `neutralize` shows "Some content was not run";
- `reject` and `bound` refuse, or fail safely, and `bound` may render.

## 5. Work B and D: checks of code nobody has run on iOS

Everything here is in `apps/mobile/ios/Runner/AppDelegate.swift` (`PdfPicker`,
`BackupFiles`). CI compiles it; no one has run it.

1. **Picker (#89):**
   - Put a PDF in the simulator's Files app (drag it onto the simulator
     window).
   - In the app, go to Files tab, then Open a PDF, then pick it. It should open
     in the viewer.
   - After going back, `…/tmp/picked` in the app container should be empty:
     `xcrun simctl get_app_container booted dev.paperwarden.paperwarden data`.
2. **Settings database (#64):**
   - `Library/Application Support/PaperWarden/paperwarden.db` exists in the app
     container.
   - Set the theme to Dark, quit and relaunch: it should still be Dark.
3. **Backup (#64):**
   - Settings, then Backup, then Export settings, and save to Files. The file
     holds `"theme": "dark"`.
   - Switch to Light, then Import settings and pick the file. The preview shows
     "Theme: Light → Dark", and Import applies it.
4. **Optional, system SQLite on iOS 17:**
   - The store needs SQLite 3.43 or later (FTS5 `contentless_delete`), and
     `libsqlite3-sys` assumes 3.45.3. CI only runs the newest iOS. To check the
     oldest supported iOS, install the **iOS 17** simulator runtime (Xcode,
     then Settings, then Components; it is several GB: ask the user first).
   - Then:

     ```sh
     cd core
     IPHONEOS_DEPLOYMENT_TARGET=17.0 CARGO_TARGET_AARCH64_APPLE_IOS_SIM_RUNNER="xcrun simctl spawn <iOS 17 udid>" \
       cargo test -p paperwarden-store --target aarch64-apple-ios-sim
     ```

   - If it fails, record the SQLite version (`sqlite_has_fts5_and_json`
     prints it) and tell the user. The decision between raising the minimum
     iOS version and other options is theirs.

Fix any bug found as its own small PR, with a test where possible.

## 6. Gates before each PR

```sh
python3 scripts/check_invariants.py
python3 scripts/check_licenses.py
(cd core && cargo fmt --all -- --check && cargo clippy -p paperwarden_bridge -p paperwarden-pdf --all-targets --all-features -- -D warnings && cargo test --workspace --locked)
(cd apps/mobile && dart format --output=none --set-exit-if-changed lib test integration_test && flutter analyze && flutter test)
(cd apps/mobile && flutter build ios --simulator --no-codesign && python3 ../../scripts/check_privacy_manifest.py --app build/ios/iphonesimulator/Runner.app)
```

PDFium's Rust tests need the library and are ignored by default. On the Mac:

```sh
PDFIUM_LIB=<path to the macOS or simulator library> cargo test -p paperwarden-pdf -- --include-ignored
```

This is optional, because the `pdfium-ios` CI job runs them on the simulator.

## 7. Known pitfalls

- **Deployment target:** C and C++ built through `cc` for iOS must target iOS
  17. `IPHONEOS_DEPLOYMENT_TARGET=17.0` is needed for cargo builds outside
  Xcode; the `qpdf` and `ocr` build scripts refuse to build without it.
- **qpdf sources:** qpdf's sources are not fetched by default, and the bridge
  then builds without qpdf, which is fine for this work. If you do run
  `scripts/fetch_qpdf.py`, libjpeg may come from its Debian mirror when
  ijg.org is down; that is expected and verified.
- **Static bridge library:** the bridge is a static library in Xcode, so a
  system library Rust links (like `sqlite3`) must also be listed in the
  podspec. Do the same for anything new.
- **Merge waits:** GitHub's macOS runners are sometimes short of capacity. A job
  "cancelled" with "not acquired by Runner" is not a code failure; re-run it.
- **Privacy manifest:** `check_privacy_manifest.py` fails the build if a
  binary uses a required-reason API the manifest does not declare. Do not
  declare new reasons to pass it without asking the user (see ADR-0006's
  amendment for how the SQLite case was decided).

## 8. When done

- **Merge and close:**
  - Merge the #91 PR (its body says `Closes #91`) and close **#69** with a
    comment linking it.
  - If the work B checks pass, comment the results on #69 or #91.
- **Leave open:** #6 (licence) waits for the second maintainer; leave it.
- **Tell the user** what was verified on the simulator, the size numbers, any
  bug fixed, and whether the iOS 17 SQLite check was run.
- **Remaining maintainer decisions** are in `docs/project/OPEN_DECISIONS.md`.
