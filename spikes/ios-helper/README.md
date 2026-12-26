# Trial: PDFium and qpdf in an iOS helper process (#151)

A throwaway app that runs the project's own PDFium and qpdf code in an
Enhanced Security helper extension (iOS 26 and later) and measures how it
behaves. **Not for merging, and not a design for the real app.** The results
are on #151; the raw ones of the simulator run are in `evidence/`.

- `App/` starts the helper, gives it work, crashes it, hangs it and records
  each step in `Documents/results.jsonl`.
- `Helper/` is the extension. `engines/` puts `render_in_process` and
  `transform_bytes` behind two C functions.
- `Shared/` is what both use.

## Run it

Needs Xcode 27, XcodeGen, `scripts/fetch_qpdf.py` and
`scripts/make_pdfium_xcframework.sh`. In this folder:

    mkdir -p corpus && find ../../tests/corpus -name '*.pdf' -exec cp {} corpus/ \;
    (cd engines && IPHONEOS_DEPLOYMENT_TARGET=26.0 cargo build --release \
      --target aarch64-apple-ios-sim --target aarch64-apple-ios)
    xcodegen generate

Then run the `Trial` scheme. On an iPhone it has to be signed; do not commit
the signing settings.

The memory test takes memory until something stops it, 4 GB at most.
