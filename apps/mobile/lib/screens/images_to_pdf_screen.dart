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
import 'scan_screen.dart' show combineFailureReason, scanBackendProvider;
import 'viewer_screen.dart';

/// The page each image is placed on.
enum ImagePageSize {
  fit('Fit image', 'The page is the shape of the image', ScanMode.fitImage),
  a4('A4', 'On A4 paper, with a margin', ScanMode.a4),
  letter('Letter', 'On US Letter paper, with a margin', ScanMode.letter);

  const ImagePageSize(this.label, this.description, this.mode);

  final String label;
  final String description;

  /// What the service is asked to do.
  final ScanMode mode;
}

/// Shown while an image is added.
const addingImageTitle = 'Adding the image…';

/// Shown while every page is made again at a new size.
const resizingTitle = 'Changing the page size…';

/// Shown while the pages are combined.
const makingPdfTitle = 'Making the PDF…';

/// Shown when the page limit is reached.
const imageLimitMessage = 'A PDF holds up to $maxScanPages images.';

/// The name offered when saving: "Images 2026-12-14 09.45.pdf".
String imagesFileName(DateTime time) {
  String two(int value) => value.toString().padLeft(2, '0');
  return 'Images ${time.year}-${two(time.month)}-${two(time.day)} '
      '${two(time.hour)}.${two(time.minute)}.pdf';
}

/// Why an image could not be added, in the user's words.
String imageFailureReason(BridgeErrorKind kind) => switch (kind) {
      BridgeErrorKind.refused =>
        "This file isn't a PNG or JPEG image PaperWarden can read, or it is "
            'too large.',
      BridgeErrorKind.timedOut => 'This image took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this device for this image.",
      _ => "PaperWarden couldn't read this image. It may be damaged.",
    };

/// Makes one PDF of PNG and JPEG images, one image per page (#121).
///
/// Unlike Scan, the pictures are kept as they are: colours, framing and,
/// for PNG, every pixel. Each image arrives as a private copy (#89) and is
/// decoded and written as a one-page PDF in the isolated service, never in
/// the app, which only pre-checks the PDF that comes back; the thumbnails
/// are drawn from those PDFs by the same service. The copies are kept until
/// the screen closes so the page size can be changed, and pages are
/// combined with the merge job.
class ImagesToPdfScreen extends ConsumerStatefulWidget {
  const ImagesToPdfScreen({super.key});

  @override
  ConsumerState<ImagesToPdfScreen> createState() => _ImagesToPdfScreenState();
}

sealed class _Phase {
  const _Phase();
}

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
  _Page(this.image, this.pdf);

  /// The picked image's private copy, kept to make the page again.
  final PickedPdf image;
  ResultPdf pdf;
  PageImage? thumbnail;
  var thumbnailFailed = false;
  ViewerCancel? loading;

  void clearThumbnail() {
    loading?.cancel();
    loading = null;
    thumbnail?.dispose();
    thumbnail = null;
    thumbnailFailed = false;
  }
}

class _ImagesToPdfScreenState extends ConsumerState<ImagesToPdfScreen> {
  _Phase _phase = const _Pages();
  final _pages = <_Page>[];
  var _size = ImagePageSize.fit;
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
      _drop(page);
    }
    super.dispose();
  }

  void _drop(_Page page) {
    page.clearThumbnail();
    _backend.discard(page.pdf);
    page.image.release();
  }

  void _show(String message) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  Future<void> _add() async {
    if (_pages.length >= maxScanPages) return _show(imageLimitMessage);
    setState(() => _adding = true);
    final result = await ref.read(imagePickerProvider).pick();
    if (!mounted) {
      if (result is PickedPdf) result.release();
      return;
    }
    setState(() => _adding = false);
    switch (result) {
      case PickedPdf():
        await _convert(result);
      case PickCancelled():
        break;
      case PickFailed(:final reason):
        _show(pickFailureMessage(reason));
    }
  }

  Future<void> _convert(PickedPdf image) async {
    final cancel = ViewerCancel();
    setState(() => _phase = _Working(addingImageTitle, cancel));
    try {
      final pdf = await _backend.scan(image.path, cancel, mode: _size.mode);
      if (!mounted) {
        _backend.discard(pdf);
        image.release();
        return;
      }
      final page = _Page(image, pdf);
      setState(() {
        _pages.add(page);
        _phase = const _Pages();
      });
      _loadThumbnail(page);
    } on BridgeError catch (error) {
      image.release();
      if (!mounted) return;
      setState(() => _phase = const _Pages());
      if (error.kind != BridgeErrorKind.cancelled) {
        _show(imageFailureReason(error.kind));
      }
    }
  }

  /// Makes every page again at [size]. All or nothing: if any page fails
  /// or the user cancels, the pages stay as they were.
  Future<void> _resize(ImagePageSize size) async {
    if (size == _size) return;
    if (_pages.isEmpty) return setState(() => _size = size);
    final cancel = ViewerCancel();
    setState(() => _phase = _Working(resizingTitle, cancel));
    final made = <ResultPdf>[];
    try {
      for (final page in _pages) {
        made.add(await _backend.scan(page.image.path, cancel, mode: size.mode));
      }
    } on BridgeError catch (error) {
      for (final pdf in made) {
        _backend.discard(pdf);
      }
      if (!mounted) return;
      setState(() => _phase = const _Pages());
      if (error.kind != BridgeErrorKind.cancelled) {
        _show(imageFailureReason(error.kind));
      }
      return;
    }
    if (!mounted) {
      for (final pdf in made) {
        _backend.discard(pdf);
      }
      return;
    }
    setState(() {
      for (final (index, page) in _pages.indexed) {
        _backend.discard(page.pdf);
        page
          ..pdf = made[index]
          ..clearThumbnail();
      }
      _size = size;
      _phase = const _Pages();
    });
    for (final page in _pages) {
      _loadThumbnail(page);
    }
  }

  Future<void> _loadThumbnail(_Page page) async {
    final cancel = ViewerCancel();
    page.loading = cancel;
    final pdf = page.pdf;
    final ratio = MediaQuery.devicePixelRatioOf(context);
    try {
      final image = await _viewer.render(
        pdf.path,
        page: 0,
        maxWidth: (60 * ratio).round(),
        maxHeight: (80 * ratio).round(),
        cancel: cancel,
      );
      if (!mounted ||
          cancel.isCancelled ||
          !_pages.contains(page) ||
          !identical(page.pdf, pdf)) {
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
    _drop(page);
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
    setState(() => _phase = _Working(makingPdfTitle, cancel));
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
    final name = imagesFileName(DateTime.now());
    try {
      if (await _backend.save(document, name)) {
        message = savedMessage;
        noteSaved(ref, 'Images to PDF', name);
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
            name: imagesFileName(DateTime.now()),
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
      _drop(page);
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
      appBar: AppBar(title: const Text('Images to PDF')),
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
          child: ListView(
            padding: const EdgeInsets.all(Space.lg),
            children: [
              if (_pages.isEmpty) ...[
                Text(
                  'Choose PNG or JPEG images, one page each, in the order you '
                  'want. They keep their colours and framing; to straighten '
                  'photos of paper, use Scan instead.',
                  style:
                      text.bodyMedium?.copyWith(color: palette.textSecondary),
                ),
                const SizedBox(height: Space.lg),
              ],
              Text('Page size', style: text.titleSmall),
              const SizedBox(height: Space.sm),
              SegmentedButton<ImagePageSize>(
                segments: [
                  for (final size in ImagePageSize.values)
                    ButtonSegment(
                      value: size,
                      label: Text(size.label),
                      tooltip: size.description,
                    ),
                ],
                selected: {_size},
                onSelectionChanged: (value) => _resize(value.single),
              ),
              const SizedBox(height: Space.xs),
              Text(
                _size.description,
                style: text.bodySmall?.copyWith(color: palette.textSecondary),
              ),
              const SizedBox(height: Space.lg),
              if (_pages.isEmpty)
                Icon(Icons.collections_outlined,
                    size: 48, color: palette.textSecondary)
              else
                for (final (index, page) in _pages.indexed) ...[
                  if (index > 0) const SizedBox(height: Space.sm),
                  _pageTile(context, page, index),
                ],
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(Space.lg, 0, Space.lg, Space.lg),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (full) ...[
                Text(
                  imageLimitMessage,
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
                            onPressed: _adding ? null : _add,
                            icon:
                                const Icon(Icons.add_photo_alternate_outlined),
                            label: const Text('Choose image'),
                          )
                        : OutlinedButton.icon(
                            onPressed: _adding || full ? null : _add,
                            icon:
                                const Icon(Icons.add_photo_alternate_outlined),
                            label: const Text('Add image'),
                          ),
                  ),
                  if (_pages.isNotEmpty) ...[
                    const SizedBox(width: Space.md),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _makePdf,
                        icon: const Icon(Icons.picture_as_pdf_outlined),
                        label: Text(_pages.length == 1
                            ? 'Make PDF (1 page)'
                            : 'Make PDF (${_pages.length})'),
                      ),
                    ),
                  ],
                ],
              ),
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
                    page.image.name ?? 'Page $number',
                    overflow: TextOverflow.ellipsis,
                    style: text.titleSmall?.copyWith(color: palette.text),
                  ),
                  Text(
                    'Page $number · ${formatSize(page.pdf.bytes)}',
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
          child: const Text('Back to images'),
        ),
        TextButton(
          style: TextButton.styleFrom(foregroundColor: palette.text),
          onPressed: _startOver,
          child: const Text('Start again'),
        ),
      ],
    );
  }
}
