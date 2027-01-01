# Changelog

All notable changes are documented here. What each release does, in short, is in
`docs/project/releases/`.

## Unreleased

- New look on every screen: each is a sheet of paper whose bottom edge is a
  warden's jacket. The app has two places, Papers and Tools, with Scan between
  them, and works with text at twice the size, in day and night.
- Six uniforms (navy, khaki, forest, burgundy, charcoal and copper) colour the
  app, and its icon on the home screen with it.
- Put on guard: blacks out words, removes hidden details and adds a password
  in one go, and makes one protected copy. The list remembers what was done.
- Papers shows the first page of each listed document. The pages are drawn
  again each time and never saved; a paper on guard shows a blank one.
- Hidden details and batches leave out comments unless told otherwise. Links
  stay.
- Adding and removing a password are one tool.
- PDFs with a password open once it is typed. Other tools say at once that a
  chosen PDF has one.
- Merge, Images to PDF and Several PDFs at once take several files in one go.
- A setting skips the tools' own pages.
- Going back asks first when boxes, moved pages, answers or a signature would
  be lost.
- Fixed: after an update from an earlier test version, listed files could no
  longer be read.

## 0.1.0

The first public test version, for Android. Below is everything since the
project began.

- Releases are built and checked by `scripts/release_android.py`, and signed in
  a separate step that no build or CI job takes part in
  (`docs/project/RELEASE_CHECKLIST.md`).
- Fixed: a PDF cut off before its end could not be compressed, and Repair gave
  back a copy that was still damaged.
- On iPhone, the tools that cannot run there yet are shown dimmed with "Not
  on iPhone yet", on Home and in Tools, instead of failing after a file is
  chosen (ADR-0010). Security check still opens. The viewer does not offer
  Find there yet.
- Security check finds ActiveX controls and embedded objects by what the
  document says they are, so renaming the part no longer hides them. This
  covers Word, Excel, PowerPoint and OpenDocument files.
- Fixed: two PDFs drawn at the same moment, before any other, could make one
  of them fail, because PDFium was loaded twice.
- Batch: repairs, cleans, rotates, compresses and password-protects up to 20
  PDFs in one go, and saves the copies into a folder. One that fails does not
  stop the others, and a half-done file is never kept. The steps can be saved
  to run again (and are in the settings backup); a password never is.
- Fill in form: lists the fields of a PDF form (text, check boxes, radio
  buttons and lists) to fill in, and writes the answers into a copy, drawn so
  that every viewer shows them. qpdf does it in the isolated service. No
  script in the form runs, so totals a form works out are left as they are.
  Letters outside Windows-1252 cannot be written yet.
- The viewer zooms, up to five times: pinch, tap twice, or use the buttons
  beside the page arrows. Enlarged pages move sideways too, and those on the
  screen are drawn again so that they stay sharp.
- The viewer finds words in a PDF: every match is marked on the pages, and
  arrows step through them. The search runs in the isolated service.
- Fixed the job history leaving out pictures Convert saved to a folder, and
  naming a scan or an Images to PDF file a minute off when the save dialog
  stayed open past the minute.
- Files and Home can list the PDFs you open or save, as references only
  (ADR-0009): search by name, filter by where they came from, sort them into
  folders, open them again with a tap. Android keeps read access to those files
  only. It is off until you turn on "Remember files" in Settings; turning it
  off again forgets them all.
- The job history now records what you save with each tool, and Settings shows
  it. Until now its controls existed but nothing was ever recorded.
- Every row in Settings now works:
  - App Lock asks for a PIN of 4 to 12 digits when the app starts and when it
    returns after a minute away, on its own keypad, and keeps the app out of
    screenshots and the recents view. The Rust store keeps only a salted
    PBKDF2-HMAC-SHA256 hash, in a table no backup or setting can reach, and
    makes tries wait after five wrong PINs (30 seconds, doubling to 15
    minutes), across restarts. It keeps others out of the app; it does not
    encrypt anything, and the row says so.
  - On iOS, the App Lock text leaves out screenshots, which are not blocked
    there yet, and says that a forgotten PIN means installing the app again.
  - Biometric Unlock uses Android's own prompt (Android 9 and later). The app
    learns only whether it succeeded. It adds the `USE_BIOMETRIC` permission.
  - Default picture format sets what Convert starts with.
  - Storage used shows what the app keeps on the device, and Clear cache
    removes its temporary files.
- Added Security check (Tools, phase 8): pick any file to see what it really
  is and what in it could act on its own or mislead, before opening it.
  - The file is identified by content, never by name. It reports programs,
    disguised or wrong names, Office macros, ActiveX, embedded objects,
    content loaded from elsewhere (with the host), XML entity declarations,
    scripts, unsafe archive entries, decompression bombs and more. For PDFs
    it shows what the pre-check finds.
  - `paperwarden-inspect` is bounded safe Rust: nothing is run, fetched,
    extracted to disk or decoded as a picture, and parts are inflated in
    memory against one budget. What it cannot read it reports as not
    checked. It has its own fuzz target, `file_inspect`.
  - The screen says it is not an antivirus and never calls a file safe.
- Fixed Stop, and closing a screen, not stopping a job that has several steps,
  such as Convert from page 2 on or the viewer drawing its first page.
- The PDF viewer works on iOS (#91, ADR-0007).
  - iOS has no isolated process, so PDFium renders in the app, behind the
    same pre-check and render bounds as on Android
    (`paperwarden_pdf::service::render_in_process`). Android is unchanged.
  - `scripts/make_pdfium_xcframework.sh` packs the pinned, verified PDFium
    builds, and the bridge's podspec embeds and signs them in the app.
  - iOS CI builds the app with PDFium, records the release app's size, and
    runs the viewer's corpus test on a simulator.
- Added Find text to redact (in Redact, phase 9): search a PDF for text that
  looks sensitive, or for typed words such as a name, and choose which finds
  to black out. Each becomes a box that can still be changed on the page.
  - It looks for email addresses, phone numbers, card numbers (Luhn check),
    IBANs (check digits and country length), US social security numbers and
    IPv4 addresses. The detector is bounded safe Rust
    (`paperwarden_core::sensitive`) without regular expressions.
  - A new service call reads every page's text with PDFium in the isolated
    process and answers with each find's page, text and boxes, in the page
    as shown (rotation and crop box included). The app checks the answer
    before using it. Nothing searched for or found is stored or logged.
  - The screen says that finds are suggestions, that names and addresses
    are not recognized, and how many pages have no text to search.
- The scripts that fetch PDFium, qpdf and Tesseract work with the Python in
  Apple's command-line tools (3.9.6), so an iOS build needs no other Python.
- The iOS app links with the qpdf sources present (`scripts/fetch_qpdf.py`):
  the bridge's podspec now asks for the C++ library that qpdf needs.
- Added Convert (Tools and Home, #126), built only on engines the app
  already runs in its isolated service:
  - PDF to pictures: each page drawn by PDFium as PNG or JPEG, at up to
    1200, 2000 or 3500 pixels, saved together in a folder the user chooses
    (the Storage Access Framework's folder picker; no permission).
  - PDF to text: the text PDFium reads on every page, shown, copied or
    saved as a .txt file. A PDF without text points to Recognize text.
  - Picture to PNG or JPEG: decoded and written again in the image service,
    optionally no larger than 2048 or 1024 pixels. The result is upright and
    keeps no metadata (no camera details or location).
  - The app never decodes a picture: it checks a converted file's structure
    (format, size, complete) before saving it, and encodes page pictures
    from the render service's verified PPM.
  - Pictures to PDF links to Images to PDF. Word, Excel and PowerPoint are
    not offered, and the screen says why: there is no Office engine
    (`ARCHITECTURE.md`, PW-013).
- Fixed pages being slow to draw on phones: the render service wrote each
  pixel to its output on its own, millions of writes a page. It now writes
  them in large pieces.
- Added Redact (Tools, #125, phase 9): drag boxes over what others must not
  see, on any pages, and save a redacted copy as a new PDF.
  - Nothing is just covered. In the isolated service, PDFium draws each
    marked page at 200 dpi, the boxes are blacked out in the pixels, and a
    new qpdf transform (`Redact`) puts that picture in place of everything
    the page had: its text, fonts, images, comments, links, form fields,
    thumbnail and private data. The document's properties and XMP, the
    structure tree (which can repeat a page's words) and XFA forms are
    removed too, and older versions are not kept.
  - The page's comments and fields and the structure tree are emptied, not
    only taken off the page, so a bookmark, button or reply elsewhere in the
    PDF cannot keep them in the copy.
  - The copy is written only if PDFium, opening it again, finds no text on
    the redacted pages. Tests try extraction and search after redacting
    (invariant 13), in Rust with a fixture hiding the same word eight ways
    and on the device with the real PDFium.
  - Marked pages can no longer be selected or searched, and the screen
    says so. Pages without boxes are kept as they were.
- Added Sign (Tools, #124): draw your signature with a finger, drag it
  where it goes on any page, and save a signed copy as a new PDF.
  - The signature is sent to the isolated service as strokes, and a new
    qpdf transform (`Sign`) adds them to the page's content as blue or black
    lines. No image is made or decoded, and the lines stay sharp at any
    zoom. The page's own content is kept as it was, wrapped so nothing in
    it changes how the signature is drawn, and rotated or cropped pages
    are handled.
  - It is a picture of a signature, not a digital signature, and the screen
    says so. A PDF that is already digitally signed says its signed copy
    will not be.
  - The drawing is not kept once the screen closes.
- Added Organize pages (Tools, #123): choose a PDF, drag its pages into a
  new order, repeat a page or remove pages, and save the result as a new
  PDF (up to 1000 pages).
  - Each row shows a thumbnail, drawn one at a time as it scrolls into view.
  - A new qpdf transform (`Arrange`) runs in the isolated service. Like
    Extract it copies only the listed pages into a new document, so nothing
    of a page that was left out reaches the result. A repeated page is a
    page of its own that shares the first one's content.
- Added Privacy (Tools, #122): see what a PDF carries besides its pages,
  then make a clean copy without what you choose.
  - The check is the app's safe-Rust pre-check, which now also reports
    hidden data: document properties (shown with their values, decoded and
    cleaned of control and bidi characters, at most 32 of 200 characters;
    not shown for encrypted files), XMP metadata, comments and markups,
    page thumbnails, application data, earlier versions saved by
    incremental updates (a linearized file's first section is not counted)
    and digital signatures.
  - The clean copy is a new qpdf transform (`Sanitize`) in the isolated
    service. It removes, as chosen: properties and metadata, comments and
    markups, attached files, scripts and actions (JavaScript, launch, form
    submission, data import, other documents, media, XFA), and links. It
    always keeps only the newest version, and gets a new ID derived from
    its content. The copy is checked again, and the screen lists what was
    removed, what was kept and anything chosen that is still there.
  - Comments and links are kept unless the user turns them off; a signed
    PDF warns that the copy is no longer signed. True redaction is
    Redact (#125).
- Added Images to PDF (Tools, #121): choose PNG or JPEG images, one page
  each, reorder or remove them, and make one PDF.
  - Pictures are kept as they are, in colour; PNGs stay lossless. Pages can
    be the shape of the image, or A4 or Letter with a 1 cm margin (turned
    for landscape images), and changing the size remakes every page.
  - Each image is decoded in safe Rust (`png`, `zune-jpeg`, turned upright
    by its orientation tag) and written again in the isolated service, so
    no camera metadata, location included, reaches the PDF. JPEGs are
    re-encoded at quality 90 with `jpeg-encoder`; transparency is flattened
    onto white.
  - It shares Scan's service call, which now carries a mode (correct, or
    keep on a page size). Every page passes the PDF pre-check, and pages
    are combined with the merge job.
- Added Compress (Tools, #118): make a PDF smaller, at Balanced (150 ppi,
  sharp on screen and in print) or Smallest (100 ppi, for sending).
  - Photos and scans larger than their page needs are scaled down and
    re-encoded as JPEG, only where that saves at least a tenth. Text,
    vector graphics, masks, CMYK and other images are left exactly as they
    are, and objects are packed into object streams.
  - It runs as a qpdf transform in the isolated service: qpdf reads the
    image data and PaperWarden decodes, scales and encodes it in safe Rust
    (`zune-jpeg`, `jpeg-encoder`). The result is pre-checked and its page
    count verified like every transform.
  - The result shows the size before and after; a copy that is not smaller
    is not offered for saving.
  - `jpeg-encoder` is inventoried. Its licence includes the IJG term the
    bundled libjpeg already carries, allowed for that crate only in
    `deny.toml` and `check_licenses.py`.
- Added Scan (Tools and the Home quick action, #117): take a photo of each
  page, or choose photos, and PaperWarden makes one PDF of them.
  - Each photo is decoded, its page found, flattened, straightened, evened
    out and whitened in the isolated service, then written as a one-page PDF.
    Pages can be reordered and removed; several are combined with the merge
    job, and the result can be viewed and saved.
  - The page keeps its true proportions when it is recognisably A-series,
    Letter or Legal paper, and its edges are trimmed so no desk shows.
  - Photos are taken by the device's camera app through a private, unexported
    content provider. PaperWarden asks for no camera permission. The photo is
    copied, capped in size, into a private file, and deleted once scanned.
- Added Recognize text (Tools, #116): pick a PNG or JPEG photo or scan, and
  PaperWarden reads its printed text on the device, to copy or save as a
  `.txt` file.
  - The image is staged and its type checked by the job runner. It is
    decoded in safe Rust (`png`, `zune-jpeg`, with EXIF orientation) and
    read by Tesseract 5.5.5 in the isolated service, never in the app
    process. The bundled model is tessdata_fast English.
  - Text read with low confidence is flagged. There is no image preview,
    because Flutter would decode the untrusted image in the app process.
  - The picker takes MIME types (PDF by default; PNG and JPEG for OCR).
  - Tesseract's and Leptonica's licences are in the open-source notices, and
    `zune-jpeg` and `zune-core` are inventoried. CI fetches the Tesseract
    sources and checks that the APK carries Tesseract and the stored model.
  - The OCR build renames its zlib's `z_errmsg`, so it can link beside
    qpdf's zlib in one library.
  - Tesseract is built with `TESSERACT_IMAGEDATA_AS_PIX`, so it keeps line
    images in memory. Otherwise Leptonica round-trips them through
    `tmpfile()`, which the isolated service cannot create, and Tesseract
    aborted on the first line.
- Added five PDF tools under Tools, each one qpdf transform in the isolated
  service: Rotate pages, Extract pages, Add password (AES-256), Remove
  password and Repair PDF.
  - Rotate and Extract draw page 1 first to show the page count, and check
    the page range before running.
  - Passwords are typed twice when added, and are cleared once used.
  - As with Merge, the result can be viewed and saved, and is deleted when
    the screen closes. Results from every tool now live in `<temp>/results`,
    cleared at startup.
- The PDF viewer shows the document as one continuous vertical scroll instead
  of one page at a time. Pages are drawn in the isolated renderer one at a
  time, nearest first: the pages on screen, then the next three, then the one
  before. Nearby pages keep their pixels, so scrolling back shows them at
  once; far pages release them.
- Added the Merge PDFs screen (Tools → Merge PDFs, #111).
  - Pick PDFs, put them in order, and merge them into one.
  - Every file is checked first, and qpdf runs in the isolated service.
  - The result can be viewed and saved where the user chooses. It is
    deleted when the screen closes.
  - The save dialog now also writes PDFs, copied from the app's cache
    without loading them whole.
- Moved to `pdfium-render` 0.9.7 (#62), which makes date support optional.
  With default features off, `chrono`, `iana-time-zone` and ten other crates
  left the lockfile, and `cargo audit`'s unmaintained warning for `chrono`
  (RUSTSEC-2026-0543) no longer applies.
- Reviewed the Phase 0 documents (#4, #5, #7, #8, #9).
  - `ARCHITECTURE.md` gives each layer's status and who owns what.
  - `docs/adr/README.md` defines the ADR process, including invariant
    changes, and `docs/project/INVARIANT_ENFORCEMENT.md` maps each invariant
    to its checks.
  - `THREAT_MODEL.md` is refreshed after the spikes.
  - `THIRD_PARTY_LICENSES.md` covers every engine adopted or rejected.
  - `docs/project/OPEN_DECISIONS.md` lists what the maintainers still have to
    decide. ADR-0005 is accepted.
  - The app shows the native libraries' open-source notices under Settings →
    About → Open-source licenses.
- Established the Phase 0 repository constitution and feasibility scaffold.
- Configured the Rust core as a Cargo workspace with a shared lint policy that
  forbids unsafe code, panics, network sockets and subprocesses in production
  code, plus documented module boundaries and test conventions.
- Added the mobile design system (light and dark palettes checked against WCAG AA)
  and the four-tab navigation shell from the approved mockups.
- Built the Home and Tools tabs. The Files shortcut works; Scan, Convert and every
  tool are marked "Coming soon" and cannot be opened until their engines pass
  feasibility.
- Built the Files tab layout (search, filters, folders and recent files) with
  empty states; it reads no files until the library model is decided.
- Built the Settings tab: a System, Light or Dark theme choice that applies
  immediately, the app version, and the privacy policy bundled for offline
  reading. Security, export and storage settings are marked "Coming soon".
- Adopted Riverpod (`flutter_riverpod` 3.5.0, MIT) for app state.
- Prototyped the Flutter-Rust bridge (flutter_rust_bridge 2.13.0 with
  Cargokit): sync and async calls, cancellation and typed errors, proven on an
  Android emulator. CI now checks generated bindings, the Android APK's Rust
  libraries and the iOS link. The license check now covers every locked
  version of a package.
- Added the isolated processing-job skeleton: content-based validation,
  bounded processors with cancellation and time limits, output verification,
  export that never overwrites, guaranteed cleanup and crash recovery.
- Added property-checking fuzz targets for job IDs, archive entry paths, the
  content validator and the whole job pipeline, plus archive entry-path rules
  that block traversal, absolute paths, backslashes, colons, control characters
  and text-direction spoofing, and decode legacy CP437 names. Fixed the scheduled fuzz workflow, which had never
  run successfully, and added a short fuzz run to pull requests.
- Proved local storage on SQLite with FTS5 (`paperwarden-store`): settings, job
  history, workflows, an opt-in contentless search index that clears without
  residue, and forward-only migrations. Tests pass on an Android emulator.
  Android backup and device transfer of app data are now off.
- Added an initial synthetic corpus of 59 CC0 fixtures generated by
  `scripts/generate_corpus.py`: valid, malformed and inert security cases for
  PDF, Office, archives, images, text, HTML and SVG, plus conversion pairs and
  OCR images with ground truth.
- Corpus manifest schema 2: category, format, media type, expected outcome,
  required engine capability, references and structural facts. CI now verifies
  every fact against the fixture bytes, self-tests the checker, reports engine
  outcomes as pending until engines exist, and keeps a per-fixture report for
  14 days.
- Proved PDFium rendering on Android (`paperwarden-pdf`, PW-010): pinned,
  verified non-V8 builds fetched by `scripts/fetch_pdfium.py`, renders bounded
  by PaperWarden, and the first engine run over the corpus through the job
  runner, with evidence kept in `docs/feasibility/evidence/PW-010/`. Added two
  stress PDFs and an extreme page-size fixture to the corpus.
- Accepted ADR-0007 (PDFium) and ADR-0006 (local data) with the maintainers'
  decisions. Investigated each PDFium corpus mismatch and added a `repair`
  corpus outcome for recoverable PDFs, which open with a warning. The PDFium
  fetch now uses HTTPS only.
- Proved PDFium rendering on iOS (PW-011): the corpus runs on an iOS simulator
  in CI with the same results as Android, and the device framework is checked
  for architecture, linked libraries, network imports and signing. Raised the
  minimum iOS version to 17.0, which PDFium requires.
- Added the PDF pre-check (`paperwarden-pdf-scan`, ADR-0007), which runs before
  PDFium opens any document. It measures every stream by decoding it under
  size, ratio, image and total bounds, and bounds nesting, objects and
  revisions. It detects recoverable damage and flags active content, including
  inside object streams. Every corpus PDF now meets its outcome at the engine
  level. Resource bounds now stop a job with a typed `LimitExceeded` error, and
  a `pdf_scan` fuzz target was added.
- Added document warnings (#61). A successful job now carries typed notices:
  a repaired file, and each kind of content that was not run. A bridge call,
  `checkPdf`, returns those notices, or a typed reason for refusing the file.
  The app has a `DocumentNotices` and a `DocumentRefusal` widget that put them
  into plain words. Each is read by screen readers as one announced block, and
  a new amber warning color meets WCAG AA in both themes.
- On Android, PDFium now runs only in an isolated service process (#59).
  The job runner stages, pre-checks and verifies in the app as before; the
  render itself happens in `RenderService`, an `android:isolatedProcess` with
  no permissions or network, which Rust confines with a memory ceiling and a
  watchdog that kills it at the time limit. Each job gets a fresh process, and
  a crash or overrun there is a typed error that leaves no workspace. CI checks
  the merged manifest and that the APK carries PDFium for every ABI.
- Prototyped qpdf 12.4.2 for PDF structure tools (PW-012, #15): rewrite and
  repair, rotate, extract and merge pages, and AES-256 encryption and
  decryption, through the job runner with the PDF pre-check before qpdf and
  verified output after it. qpdf is built from pinned upstream source with its
  own crypto, its unbounded default limits are replaced, and it never prints.
  Every corpus PDF gives the same result on Windows, the Android emulator and
  in CI; qpdf adds about 2.8 MB to an arm64 binary.
- Prototyped Tesseract OCR (PW-015, #18; `paperwarden-ocr`, not yet in the
  app). Tesseract 5.5.5 (LSTM only) and Leptonica 1.87.0 (no image codecs)
  are built from pinned source by `scripts/fetch_tesseract.py`. Images are
  decoded in safe Rust and the English model is loaded from memory. It reads
  the corpus's OCR fixtures and an A4 page exactly on Windows and the Android
  emulator, finds quarter-turned pages, and writes a searchable text layer.
  It adds about 6.8 MB per ABI with English. Its time limit only holds
  between words, so it needs the isolated service before it ships.
- Compared scan-correction options (PW-016, #19; `paperwarden-scan`, not yet
  in the app). It is a dependency-free, safe-Rust pipeline: it finds the page
  by brightness, undoes the perspective with a homography, removes tilt by
  projection profile, and evens out the lighting. On synthetic photos it
  finds the corners within 6 to 13 px. It corrects a 12-megapixel photo in
  under a second on the Android emulator and adds about 54 KB. OpenCV,
  `imageproc` (30 crates), ML Kit (Play services) and VisionKit (iOS only)
  are compared in `docs/feasibility/PW-016-scan-correction.md`. Real photos
  are the open question.
- Settings and saved workflows can be backed up by hand (PW-040, #64; core
  only). `Store::export_backup` writes one versioned JSON file, never job
  history, the search index, its switch, or document content. Importing
  treats the file as hostile. `parse_backup` refuses anything but the exact
  format and version, within size, count and depth limits and the store's
  own key and value rules. `import_changes` lists what would change before
  anything is written, and `apply_backup` stores it in one transaction. It
  never deletes, and never runs anything. A new fuzz target, `backup_parse`,
  checks that any accepted file survives a round trip unchanged.
- The app keeps its settings in the local database (#64): the theme now
  survives restarts. Settings → Backup can export settings and saved
  workflows to a file the user picks (the Storage Access Framework on
  Android, Files on iOS) and import one. Import shows what would change and
  writes nothing until the user confirms. The database is in app-private
  storage that is excluded from backups (`noBackupFilesDir`, or Application
  Support marked as excluded on iOS).
- Added the iOS privacy manifest (`PrivacyInfo.xcprivacy`): no tracking, no
  collected data, and the file-timestamp reason PDFium and the core need. CI
  checks that the built app carries it and that it declares every
  required-reason API the app's binaries import.
- The PDF pre-check now measures encrypted PDFs that open without a password
  (#67). It decrypts them in memory with the standard security handler (RC4,
  AES-128 or AES-256, revisions 2 to 6), checking the password first, and
  applies the same bounds and checks. PDFs that need a password are refused
  with their own reason. Six encrypted corpus fixtures, made with pypdf,
  cover each kind, an encrypted bomb and encrypted JavaScript.
- Strengthened the product-invariant CI: permission allowlist and merged
  release-manifest check, network-API and entitlement scan, ads/telemetry/
  network dependency denylist, lockfile classification, secret scan, and
  required gate workflows, with self-tests and documented limits.

- On Android, qpdf now runs only in the isolated service process, next to
  PDFium (PW-044, #80). `transform_pdf` runs rewrite, rotate, extract,
  encrypt and decrypt through the job runner; the service confines itself as
  for rendering (watchdog, memory ceiling, one job per process), transforms
  the document in memory and checks the result before writing it. A job past
  its time limit is killed with its process. Extracting pages now copies only
  those pages into a new document, so nothing of the others reaches it.
- A job can now take an ordered list of inputs (PW-045, #82):
  `JobRunner::run_many` stages up to 32, validating each by content before the
  next is read, within the job's one input limit, and removes every staged
  copy whatever the outcome. qpdf merges them as a job (`merge_bytes`):
  every input is pre-checked, only pages are copied from the second and later
  documents, and the result's page count must be the sum of the inputs'.
- On Android, merging runs in the isolated service too (PW-047, #84):
  `merge_pdfs` stages and pre-checks every input in the app, then hands the
  service one descriptor per input, in order, through the same in-memory
  pipe as the transform; qpdf merges them there under the same confinement.
- Fuzzing now covers qpdf (#81): `qpdf_transform` runs hostile bytes through
  `transform_bytes` and `merge_bytes` with PaperWarden's limits in effect,
  with qpdf built for coverage in CI, and `transform_spec` fuzzes the
  transform encoding the isolated service decodes.
- The render service now renders any page, not only the first (PW-048,
  #88): `render_pdf` takes a page index and returns the document's page count
  and the page's text for screen readers (at most 64 KiB). The service checks
  the page against the document and answers with the count, the text and the
  image together; the app checks that answer before it keeps the image.
- A PDF the user picks can be opened (PW-049, #89): `DocumentPicker.pick`
  shows the system picker (Storage Access Framework on Android, Files on
  iOS) and returns a private copy, or a typed cancellation or failure. The
  core prepares an empty destination in a fresh workspace in app-private
  storage, the platform adapter copies the picked file's bytes into it and
  stops past the job input limit, and the core checks the copy. The original
  is only read. The copy is removed when released, and copies a crash left
  behind are removed at startup. No permission or entitlement is added.
- PDFs can be viewed (PW-050, #90): "Open a PDF" on the Files tab picks a
  file and shows it. The viewer checks it first and shows the refusal, or the
  pages with what the user must be told above the first. Pages draw one at a
  time in the isolated service while on screen, can be stopped, and release
  their pixels off screen. Each page is labelled with its number and carries
  its text for screen readers; page buttons work without gestures; contrast
  and tap targets are tested in both themes. Job workspaces and drawn pages a
  crash left behind are removed at startup (`recover_jobs`).
- Added the job history controls (#63). Settings can turn history off, keep
  it without file names (which also removes saved names from the database
  files) or clear it, and the Rust store enforces each choice. They use the
  same local database as the other settings (#64). `PRIVACY.md` describes
  the controls.
