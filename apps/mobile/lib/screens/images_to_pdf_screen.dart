import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_picker.dart';
import '../documents/scan_backend.dart';
import '../documents/viewer_backend.dart';
import '../src/rust/api/probe.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/file_picking.dart';
import '../widgets/jacket.dart';
import '../widgets/page_grid.dart';
import '../widgets/paper.dart';
import '../widgets/screens.dart';
import '../widgets/tool_drawing.dart';
import '../widgets/tool_layouts.dart';
import 'ocr_screen.dart' show imagePickerProvider;
import 'organize_screen.dart' show pagesCount;
import 'scan_screen.dart' show combineFailureReason, scanBackendProvider;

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
String addingTitle(int number, int count) =>
    count == 1 ? 'Adding the image…' : 'Adding image $number of $count…';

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
        "There isn't enough space on this phone for this image.",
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
  const _Done(this.document, this.name);
  final ResultPdf document;

  /// Named once: the screen can stay open past the minute.
  final String name;
}

class _Page {
  _Page(this.image, this.pdf);

  /// The picked image's private copy, kept to make the page again.
  final PickedPdf image;
  ResultPdf pdf;
}

class _ImagesToPdfScreenState extends ConsumerState<ImagesToPdfScreen>
    with PicksFile {
  _Phase _phase = const _Pages();
  final _pages = <_Page>[];
  var _size = ImagePageSize.fit;

  /// Read once: `dispose` still needs it, and `ref` is gone by then.
  late final ScanBackend _backend;

  @override
  void initState() {
    super.initState();
    _backend = ref.read(scanBackendProvider);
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
    _backend.discard(page.pdf);
    page.image.release();
  }

  Future<void> _add() async {
    final images = await pickFiles(
      picker: ref.read(imagePickerProvider),
      limit: maxScanPages - _pages.length,
      full: imageLimitMessage,
    );
    if (images.isNotEmpty) await _convert(images);
  }

  /// Makes a page of each of [images]. One that fails is left out.
  Future<void> _convert(List<PickedPdf> images) async {
    final cancel = ViewerCancel();
    BridgeErrorKind? failed;
    for (final (index, image) in images.indexed) {
      if (!mounted || cancel.isCancelled) {
        image.release();
        continue;
      }
      setState(
        () => _phase = _Working(addingTitle(index + 1, images.length), cancel),
      );
      try {
        final pdf = await _backend.scan(image.path, cancel, mode: _size.mode);
        if (mounted) {
          _pages.add(_Page(image, pdf));
        } else {
          _backend.discard(pdf);
          image.release();
        }
      } on BridgeError catch (error) {
        image.release();
        if (error.kind != BridgeErrorKind.cancelled) failed = error.kind;
      }
    }
    if (!mounted) return;
    setState(() => _phase = const _Pages());
    if (failed != null) say(context, imageFailureReason(failed));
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
        say(context, imageFailureReason(error.kind));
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
        page.pdf = made[index];
      }
      _size = size;
      _phase = const _Pages();
    });
  }

  void _remove(int index) {
    final page = _pages[index];
    setState(() => _pages.removeAt(index));
    _drop(page);
  }

  void _move(int from, int to) =>
      setState(() => _pages.insert(to, _pages.removeAt(from)));

  Future<void> _makePdf() async {
    final cancel = ViewerCancel();
    setState(() => _phase = _Working(makingPdfTitle, cancel));
    _Phase next = const _Pages();
    try {
      next = _Done(
        await _backend.combine([for (final page in _pages) page.pdf], cancel),
        imagesFileName(DateTime.now()),
      );
    } on BridgeError catch (error) {
      if (mounted && error.kind != BridgeErrorKind.cancelled) {
        say(context, combineFailureReason(error.kind));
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

  void _backToPages() {
    _discardDocument();
    setState(() => _phase = const _Pages());
  }

  @override
  Widget build(BuildContext context) => switch (_phase) {
        _Pages() => _pages.isEmpty
            ? ToolStart(
                title: 'Images to PDF',
                message: 'Each picture becomes a page, with its own colours '
                    'and framing. To straighten photos of paper, use Scan.',
                drawing: ToolDrawing.imagesToPdf,
                action: JacketAction('Choose images', picking ? null : _add),
              )
            : _pagesView(context),
        _Working(:final title, :final cancel) => ToolWorking(
            tool: 'Images to PDF',
            status: title,
            path: _pages.firstOrNull?.pdf.path,
            onCancel: cancel.cancel,
          ),
        _Done(:final document, :final name) => ToolDone(
            tool: 'Images to PDF',
            title: _pages.length == 1
                ? 'Your picture is a PDF'
                : 'Your pictures are one PDF',
            result: document,
            name: name,
            save: _backend.save,
            noteAs: 'Images to PDF',
            detail: pagesCount(_pages.length),
            onBack: _backToPages,
            backLabel: 'Back to the pictures',
          ),
      };

  Widget _pagesView(BuildContext context) {
    final full = _pages.length >= maxScanPages;
    return SheetScreen(
      title: 'Images to PDF',
      jacket: JacketBar(
        JacketAction('Make PDF, ${pagesCount(_pages.length)}', _makePdf),
      ),
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.only(top: Space.sm),
          sliver: SliverGrid.builder(
            gridDelegate: pageGridDelegate(context),
            itemCount: _pages.length + (full ? 0 : 1),
            itemBuilder: (context, index) {
              if (index == _pages.length) {
                return _AddCell(onTap: picking ? null : _add);
              }
              final page = _pages[index];
              final name = page.image.name;
              return MovablePage(
                index: index,
                onMove: _move,
                child: PageChoice(
                  label: '${index + 1}',
                  semanticLabel: [
                    'Page ${index + 1}',
                    if (name != null) name,
                  ].join(', '),
                  onTap: () => showPageActions(
                    context,
                    index: index,
                    count: _pages.length,
                    onMove: _move,
                    onRemove: _remove,
                  ),
                  child: MadePage(page.pdf.path),
                ),
              );
            },
          ),
        ),
        SliverList.list(
          children: [
            Hint(
              full
                  ? imageLimitMessage
                  : _pages.length == 1
                      ? 'Tap the page to remove it.'
                      : 'Hold and drag to change the order, or tap a page to '
                          'move or remove it.',
              top: Space.xl,
            ),
            const SectionLabel('Page size', rule: false),
            CellBar(
              values: ImagePageSize.values,
              label: (size) => size.label,
              chosen: _size,
              onChosen: _resize,
            ),
            Hint(_size.description),
          ],
        ),
      ],
    );
  }
}

/// Where the next page will stand.
class _AddCell extends StatelessWidget {
  const _AddCell({required this.onTap});

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Align(
        alignment: Alignment.topCenter,
        child: AspectRatio(
          aspectRatio: DressedPage.pageAspect,
          child: CustomPaint(
            painter: _DashedEdge(context.palette.outline),
            child: InkWell(
              onTap: onTap,
              excludeFromSemantics: true,
              child: Center(child: LinkButton('Add', onPressed: onTap)),
            ),
          ),
        ),
      );
}

class _DashedEdge extends CustomPainter {
  const _DashedEdge(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final pen = Paint()
      ..color = color
      ..strokeWidth = 1.5;
    void line(Offset from, Offset to) {
      const dash = 5.0;
      final length = (to - from).distance;
      final step = (to - from) / length;
      for (var at = 0.0; at < length; at += 2 * dash) {
        final end = at + dash < length ? at + dash : length;
        canvas.drawLine(from + step * at, from + step * end, pen);
      }
    }

    final edge = Offset.zero & size;
    line(edge.topLeft, edge.topRight);
    line(edge.topRight, edge.bottomRight);
    line(edge.bottomRight, edge.bottomLeft);
    line(edge.bottomLeft, edge.topLeft);
  }

  @override
  bool shouldRepaint(_DashedEdge old) => old.color != color;
}
