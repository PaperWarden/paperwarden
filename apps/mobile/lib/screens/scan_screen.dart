import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../documents/scan_backend.dart';
import '../documents/viewer_backend.dart';
import '../library/library.dart';
import '../src/rust/api/probe.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/tool_status.dart';
import 'merge_screen.dart' show formatSize, saveFailedMessage, savedMessage;
import 'ocr_screen.dart' show imagePickerProvider;
import 'viewer_screen.dart';

/// The core the scan screen uses. Tests override it.
final scanBackendProvider = Provider<ScanBackend>((ref) => CoreScanBackend());

/// Shown while a photo is corrected.
const straighteningTitle = 'Straightening the page…';

/// Shown while the pages are combined.
const combiningTitle = 'Making the PDF…';

/// Shown when no camera app can take the photo.
const noCameraMessage = 'No camera app is available. Choose an image instead.';

/// Shown when the page limit is reached.
const pageLimitMessage = 'A scan holds up to $maxScanPages pages.';

/// The name offered when saving: "Scan 2026-12-13 17.45.pdf".
String scanFileName(DateTime time) {
  String two(int value) => value.toString().padLeft(2, '0');
  return 'Scan ${time.year}-${two(time.month)}-${two(time.day)} '
      '${two(time.hour)}.${two(time.minute)}.pdf';
}

/// Why a photo could not be scanned, in the user's words.
String scanFailureReason(BridgeErrorKind kind) => switch (kind) {
      BridgeErrorKind.refused =>
        "This file isn't a PNG or JPEG photo PaperWarden can read, or it is "
            'too large.',
      BridgeErrorKind.timedOut =>
        'Straightening took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this device to scan this page.",
      _ => "Something went wrong with this photo. Try taking it again.",
    };

/// Why the pages could not be made into one PDF.
String combineFailureReason(BridgeErrorKind kind) => switch (kind) {
      BridgeErrorKind.timedOut =>
        'Making the PDF took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this device to make the PDF.",
      _ => "Something went wrong while making the PDF. Try again.",
    };

/// Scans paper documents into a PDF (#117).
///
/// Each page comes from the system camera app (PaperWarden holds no camera
/// permission) or from a picked PNG or JPEG. Both arrive as a private copy
/// (#89) that is released as soon as the page is made. The photo is decoded,
/// its page found, flattened, straightened, evenly lit and whitened in the
/// isolated service, never in the app, which only pre-checks the one-page
/// PDF that comes back. The thumbnails are rendered from those PDFs by the
/// same service. Pages are combined with the merge job, and nothing is kept
/// after the screen closes unless the user saves it.
class ScanScreen extends ConsumerStatefulWidget {
  const ScanScreen({super.key});

  @override
  ConsumerState<ScanScreen> createState() => _ScanScreenState();
}

sealed class _Phase {
  const _Phase();
}

/// The pages so far, possibly none.
final class _Pages extends _Phase {
  const _Pages();
}

final class _Working extends _Phase {
  const _Working(this.title, this.cancel);
  final String title;
  final ViewerCancel cancel;
}

final class _Done extends _Phase {
  const _Done(this.document);
  final ResultPdf document;
}

class _Page {
  _Page(this.pdf);
  final ResultPdf pdf;
  PageImage? thumbnail;
  var thumbnailFailed = false;
  ViewerCancel? loading;

  void dispose() {
    loading?.cancel();
    thumbnail?.dispose();
  }
}

class _ScanScreenState extends ConsumerState<ScanScreen> {
  _Phase _phase = const _Pages();
  final _pages = <_Page>[];
  var _adding = false;
  var _saving = false;

  /// Read once: `dispose` still needs them, and `ref` is gone by then.
  late final ScanBackend _backend;
  late final ViewerBackend _viewer;

  @override
  void initState() {
    super.initState();
    _backend = ref.read(scanBackendProvider);
    _viewer = ref.read(viewerBackendProvider);
  }

  @override
  void dispose() {
    final phase = _phase;
    if (phase is _Working) phase.cancel.cancel();
    _discardDocument();
    for (final page in _pages) {
      page.dispose();
      _backend.discard(page.pdf);
    }
    super.dispose();
  }

  void _show(String message) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  /// Adds a page from the camera, or from a picked image.
  Future<void> _add({required bool camera}) async {
    if (_pages.length >= maxScanPages) return _show(pageLimitMessage);
    setState(() => _adding = true);
    final picker = ref.read(imagePickerProvider);
    final result = await (camera ? picker.takePhoto() : picker.pick());
    if (!mounted) {
      if (result is PickedPdf) result.release();
      return;
    }
    setState(() => _adding = false);
    switch (result) {
      case PickedPdf():
        await _scan(result);
      case PickCancelled():
        break;
      case PickFailed(:final reason):
        _show(camera && reason == PickFailure.unavailable
            ? noCameraMessage
            : pickFailureMessage(reason));
    }
  }

  Future<void> _scan(PickedPdf photo) async {
    final cancel = ViewerCancel();
    setState(() => _phase = _Working(straighteningTitle, cancel));
    try {
      final pdf = await _backend.scan(photo.path, cancel);
      if (!mounted) return _backend.discard(pdf);
      final page = _Page(pdf);
      setState(() {
        _pages.add(page);
        _phase = const _Pages();
      });
      _loadThumbnail(page);
    } on BridgeError catch (error) {
      if (!mounted) return;
      setState(() => _phase = const _Pages());
      if (error.kind != BridgeErrorKind.cancelled) {
        _show(scanFailureReason(error.kind));
      }
    } finally {
      // The photo is not needed once its page is made.
      photo.release();
    }
  }

  Future<void> _loadThumbnail(_Page page) async {
    final cancel = ViewerCancel();
    page.loading = cancel;
    final ratio = MediaQuery.devicePixelRatioOf(context);
    try {
      final image = await _viewer.render(
        page.pdf.path,
        page: 0,
        maxWidth: (60 * ratio).round(),
        maxHeight: (80 * ratio).round(),
        cancel: cancel,
      );
      if (!mounted || cancel.isCancelled || !_pages.contains(page)) {
        image.dispose();
        return;
      }
      setState(() {
        page.thumbnail = image;
        page.loading = null;
      });
    } on BridgeError {
      if (!mounted || cancel.isCancelled || !_pages.contains(page)) return;
      setState(() {
        page.thumbnailFailed = true;
        page.loading = null;
      });
    }
  }

  void _remove(_Page page) {
    setState(() => _pages.remove(page));
    page.dispose();
    _backend.discard(page.pdf);
  }

  void _move(_Page page, int by) {
    final from = _pages.indexOf(page);
    final to = from + by;
    if (from < 0 || to < 0 || to >= _pages.length) return;
    setState(() {
      _pages
        ..removeAt(from)
        ..insert(to, page);
    });
  }

  Future<void> _makePdf() async {
    final cancel = ViewerCancel();
    setState(() => _phase = _Working(combiningTitle, cancel));
    _Phase next = const _Pages();
    try {
      next = _Done(
        await _backend.combine([for (final page in _pages) page.pdf], cancel),
      );
    } on BridgeError catch (error) {
      if (mounted && error.kind != BridgeErrorKind.cancelled) {
        _show(combineFailureReason(error.kind));
      }
    }
    if (!mounted) {
      if (next is _Done) _discard(next.document);
      return;
    }
    setState(() => _phase = next);
  }

  /// Deletes [document] unless it is one of the pages, which stay until
  /// removed.
  void _discard(ResultPdf document) {
    if (_pages.any((page) => identical(page.pdf, document))) return;
    _backend.discard(document);
  }

  void _discardDocument() {
    final phase = _phase;
    if (phase is _Done) _discard(phase.document);
  }

  Future<void> _save(ResultPdf document) async {
    setState(() => _saving = true);
    String? message;
    // Named once: the save dialog can stay open past the minute.
    final name = scanFileName(DateTime.now());
    try {
      if (await _backend.save(document, name)) {
        message = savedMessage;
        noteSaved(ref, 'Scan', name, source: LibrarySource.scanned);
      }
    } on PlatformException {
      message = saveFailedMessage;
    }
    if (!mounted) return;
    setState(() => _saving = false);
    if (message != null) _show(message);
  }

  void _view(ResultPdf document) => Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => ViewerScreen(
            path: document.path,
            name: scanFileName(DateTime.now()),
          ),
        ),
      );

  void _backToPages() {
    _discardDocument();
    setState(() => _phase = const _Pages());
  }

  void _startOver() {
    _discardDocument();
    for (final page in _pages) {
      page.dispose();
      _backend.discard(page.pdf);
    }
    setState(() {
      _pages.clear();
      _phase = const _Pages();
    });
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final phase = _phase;
    return Scaffold(
      backgroundColor: palette.background,
      appBar: AppBar(title: const Text('Scan')),
      body: SafeArea(
        child: switch (phase) {
          _Pages() => _pagesView(context),
          _Working(:final title, :final cancel) => ToolStatus(
              busy: true,
              title: title,
              action: TextButton(
                style: TextButton.styleFrom(foregroundColor: palette.text),
                onPressed: cancel.cancel,
                child: const Text('Cancel'),
              ),
            ),
          _Done(:final document) => _done(context, document),
        },
      ),
    );
  }

  Widget _pagesView(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final full = _pages.length >= maxScanPages;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: _pages.isEmpty
              ? ListView(
                  padding: const EdgeInsets.all(Space.lg),
                  children: [
                    Text(
                      'Take a photo of each page, or choose photos you '
                      'already have. PaperWarden finds the page, straightens '
                      'it and evens out the light, on this device, and makes '
                      'one PDF.',
                      style: text.bodyMedium
                          ?.copyWith(color: palette.textSecondary),
                    ),
                    const SizedBox(height: Space.md),
                    Text(
                      'Best results: the whole page in view, on a darker '
                      'surface, in even light.',
                      style: text.bodyMedium
                          ?.copyWith(color: palette.textSecondary),
                    ),
                    const SizedBox(height: Space.xl),
                    Icon(Icons.photo_camera_outlined,
                        size: 48, color: palette.textSecondary),
                  ],
                )
              : ListView.separated(
                  padding: const EdgeInsets.all(Space.lg),
                  itemCount: _pages.length,
                  separatorBuilder: (_, __) => const SizedBox(height: Space.sm),
                  itemBuilder: (context, index) =>
                      _pageTile(context, _pages[index], index),
                ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(Space.lg, 0, Space.lg, Space.lg),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (full) ...[
                Text(
                  pageLimitMessage,
                  textAlign: TextAlign.center,
                  style: text.bodySmall?.copyWith(color: palette.textSecondary),
                ),
                const SizedBox(height: Space.sm),
              ],
              Row(
                children: [
                  Expanded(
                    child: _pages.isEmpty
                        ? FilledButton.icon(
                            onPressed: _adding || full
                                ? null
                                : () => _add(camera: true),
                            icon: const Icon(Icons.photo_camera_outlined),
                            label: const Text('Take photo'),
                          )
                        : OutlinedButton.icon(
                            onPressed: _adding || full
                                ? null
                                : () => _add(camera: true),
                            icon: const Icon(Icons.photo_camera_outlined),
                            label: const Text('Take photo'),
                          ),
                  ),
                  const SizedBox(width: Space.md),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed:
                          _adding || full ? null : () => _add(camera: false),
                      icon: const Icon(Icons.image_outlined),
                      label: const Text('Choose image'),
                    ),
                  ),
                ],
              ),
              if (_pages.isNotEmpty) ...[
                const SizedBox(height: Space.sm),
                FilledButton.icon(
                  onPressed: _makePdf,
                  icon: const Icon(Icons.picture_as_pdf_outlined),
                  label: Text(_pages.length == 1
                      ? 'Make PDF (1 page)'
                      : 'Make PDF (${_pages.length} pages)'),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _pageTile(BuildContext context, _Page page, int index) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final thumbnail = page.thumbnail;
    final number = index + 1;
    return Card(
      color: palette.surface,
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(Space.md),
        child: Row(
          children: [
            SizedBox(
              width: 60,
              height: 80,
              child: thumbnail != null
                  ? ExcludeSemantics(
                      child: Center(
                        child: DecoratedBox(
                          // A white page on a white card: the outline is
                          // its edge, drawn over the page's own pixels.
                          position: DecorationPosition.foreground,
                          decoration: BoxDecoration(
                            border: Border.all(
                              color: palette.textSecondary,
                              width: 0.5,
                            ),
                          ),
                          child: RawImage(
                            image: thumbnail.image,
                            scale: MediaQuery.devicePixelRatioOf(context),
                            fit: BoxFit.contain,
                          ),
                        ),
                      ),
                    )
                  : page.thumbnailFailed
                      ? Icon(Icons.error_outline, color: palette.textSecondary)
                      : const Center(
                          child: SizedBox.square(
                            dimension: 24,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        ),
            ),
            const SizedBox(width: Space.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Page $number',
                    style: text.titleSmall?.copyWith(color: palette.text),
                  ),
                  Text(
                    formatSize(page.pdf.bytes),
                    style:
                        text.bodySmall?.copyWith(color: palette.textSecondary),
                  ),
                ],
              ),
            ),
            if (_pages.length > 1) ...[
              IconButton(
                tooltip: 'Move page $number up',
                onPressed: index == 0 ? null : () => _move(page, -1),
                icon: const Icon(Icons.arrow_upward),
              ),
              IconButton(
                tooltip: 'Move page $number down',
                onPressed:
                    index == _pages.length - 1 ? null : () => _move(page, 1),
                icon: const Icon(Icons.arrow_downward),
              ),
            ],
            IconButton(
              tooltip: 'Remove page $number',
              onPressed: () => _remove(page),
              icon: const Icon(Icons.delete_outline),
            ),
          ],
        ),
      ),
    );
  }

  Widget _done(BuildContext context, ResultPdf document) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final count = _pages.length;
    return ListView(
      padding: const EdgeInsets.all(Space.lg),
      children: [
        Icon(Icons.check_circle_outline, size: 48, color: palette.accent),
        const SizedBox(height: Space.md),
        Semantics(
          liveRegion: true,
          child: Text(
            count == 1
                ? 'Your 1-page PDF is ready'
                : 'Your $count-page PDF is ready',
            textAlign: TextAlign.center,
            style: text.titleLarge?.copyWith(color: palette.text),
          ),
        ),
        const SizedBox(height: Space.xs),
        Text(
          '${formatSize(document.bytes)}. Save it to keep it: it is deleted '
          'when you leave this screen.',
          textAlign: TextAlign.center,
          style: text.bodyMedium?.copyWith(color: palette.textSecondary),
        ),
        const SizedBox(height: Space.xl),
        FilledButton.icon(
          onPressed: _saving ? null : () => _save(document),
          icon: const Icon(Icons.save_alt),
          label: const Text('Save to device'),
        ),
        const SizedBox(height: Space.sm),
        OutlinedButton.icon(
          onPressed: () => _view(document),
          icon: const Icon(Icons.visibility_outlined),
          label: const Text('View'),
        ),
        const SizedBox(height: Space.sm),
        TextButton(
          style: TextButton.styleFrom(foregroundColor: palette.text),
          onPressed: _backToPages,
          child: const Text('Back to pages'),
        ),
        TextButton(
          style: TextButton.styleFrom(foregroundColor: palette.text),
          onPressed: _startOver,
          child: const Text('Start a new scan'),
        ),
      ],
    );
  }
}
