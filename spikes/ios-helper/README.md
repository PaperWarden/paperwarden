# Trial: how large a file each tool can take in an iOS helper process (#151)

This branch measures the size limit of every qpdf tool. The first trial, of
the helper itself, is on `spike/151-ios-helper`; its results are kept here.

A throwaway app that runs the project's own PDFium and qpdf code in an
Enhanced Security helper extension (iOS 26 and later) and measures how it
behaves. **Not for merging, and not a design for the real app.** The results
are on #151; the raw ones are in `evidence/`:

| File | Run |
| --- | --- |
| `size-limit-iphone-14-pro-max-ios27.2.1.jsonl` | The size limit of every tool, from this branch. `size-limit-table.py` prints it as a table. |
| `iphone-14-pro-max-ios27.2.1.jsonl` | This code on an iPhone. The one to go by. |
| `iphone-without-pause.jsonl` | The same without the 100 ms pause between helpers: a few jobs die. |
| `iphone-ordinary-extension.jsonl` | Without `EnhancedSecurity()`, its build setting and its entitlements, for comparison. |
| `simulator-iphone-duo-ios27.1.jsonl` | The first version (ed7a441), which passed open files. The simulator enforces neither the sandbox nor a memory limit. |

The files below the first come from `spike/151-ios-helper`.

- `App/` makes larger and larger PDFs for every tool until one fails, tries
  that one three times and the last one that worked five times, and records
  both in `Documents/results.jsonl`.
- `Helper/` is the extension. `engines/` runs the project's own service job
  (`transform_job_many`, `transform_job_drawing`) and makes the PDFs
  (`samples.rs`). `peak` is a first estimate on a Mac.
- `Shared/` is what both use.

"As the service" is that job as it is. "In place" calls qpdf on the shared
memory without the job's own copy of the input: the least our code can need
without being rewritten.

## Run it

Needs Xcode 27, XcodeGen, `scripts/fetch_qpdf.py` and
`scripts/make_pdfium_xcframework.sh`. In this folder:

    (cd engines && IPHONEOS_DEPLOYMENT_TARGET=17.0 cargo build --release \
      --target aarch64-apple-ios-sim --target aarch64-apple-ios)
    xcodegen generate

Then run the `Trial` scheme. On an iPhone it has to be signed; do not commit
the signing settings.
