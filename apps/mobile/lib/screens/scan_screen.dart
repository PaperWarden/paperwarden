import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_picker.dart';
import '../documents/scan_backend.dart';
import '../documents/viewer_backend.dart';
import '../library/library.dart';
import '../src/rust/api/probe.dart';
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

/// The core the scan screen uses. Tests override it.
final scanBackendProvider = Provider<ScanBackend>((ref) => CoreScanBackend());

/// Shown while a photo is corrected.
const straighteningTitle = 'Straightening the page…';

/// Shown while the pages are combined.
const combiningTitle = 'Making the PDF…';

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
        "There isn't enough space on this phone to scan this page.",
      _ => "Something went wrong with this photo. Try taking it again.",
    };

/// Why the pages could not be made into one PDF.
String combineFailureReason(BridgeErrorKind kind) => switch (kind) {
      BridgeErrorKind.timedOut =>
        'Making the PDF took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this phone to make the PDF.",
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
  const _Done(this.document, this.name);
  final ResultPdf document;

  /// Named once: the screen can stay open past the minute.
  final String name;
}

class _ScanScreenState extends ConsumerState<ScanScreen> with PicksFile {
  _Phase _phase = const _Pages();

  /// Each page is a PDF of its own until they are put together.
  final _pages = <ResultPdf>[];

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
    _pages.forEach(_backend.discard);
    super.dispose();
  }

  /// Adds a page from the camera, or from a picked image.
  Future<void> _add({required bool camera}) async {
    final photo =
        await pickFile(picker: ref.read(imagePickerProvider), photo: camera);
    if (photo != null) await _scan(photo);
  }

  Future<void> _scan(PickedPdf photo) async {
    final cancel = ViewerCancel();
    setState(() => _phase = _Working(straighteningTitle, cancel));
    try {
      final pdf = await _backend.scan(photo.path, cancel);
      if (!mounted) return _backend.discard(pdf);
      setState(() {
        _pages.add(pdf);
        _phase = const _Pages();
      });
    } on BridgeError catch (error) {
      if (!mounted) return;
      setState(() => _phase = const _Pages());
      if (error.kind != BridgeErrorKind.cancelled) {
        say(context, scanFailureReason(error.kind));
      }
    } finally {
      // The photo is not needed once its page is made.
      photo.release();
    }
  }

  void _remove(int index) {
    final page = _pages[index];
    setState(() => _pages.removeAt(index));
    _backend.discard(page);
  }

  void _move(int from, int to) =>
      setState(() => _pages.insert(to, _pages.removeAt(from)));

  Future<void> _makePdf() async {
    final cancel = ViewerCancel();
    setState(() => _phase = _Working(combiningTitle, cancel));
    _Phase next = const _Pages();
    try {
      next = _Done(
        await _backend.combine([..._pages], cancel),
        scanFileName(DateTime.now()),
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
    if (_pages.any((page) => identical(page, document))) return;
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

  Future<void> _askLeave() async {
    final leave = await askOnPaper(
      context,
      title: 'Leave without saving?',
      message: _pages.length == 1
          ? 'The page you scanned will be deleted.'
          : 'The ${_pages.length} pages you scanned will be deleted.',
      yes: 'Stay',
      no: 'Leave',
    );
    if (leave == false && mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) => switch (_phase) {
        _Pages() => _pages.isEmpty
            ? ToolStart(
                title: 'Scan',
                message: 'Photograph each page on a darker surface, in even '
                    'light. PaperWarden straightens it for you.',
                drawing: ToolDrawing.scan,
                action: JacketAction(
                  'Take photo',
                  picking ? null : () => _add(camera: true),
                ),
                second: JacketAction(
                  useImageLabel,
                  picking ? null : () => _add(camera: false),
                ),
              )
            : PopScope(
                canPop: false,
                onPopInvokedWithResult: (popped, _) {
                  if (!popped) _askLeave();
                },
                child: _pagesView(context),
              ),
        _Working(:final title, :final cancel) => ToolWorking(
            tool: 'Scan',
            status: title,
            path: _pages.firstOrNull?.path,
            onCancel: cancel.cancel,
          ),
        _Done(:final document, :final name) => ToolDone(
            tool: 'Scan',
            title: _pages.length == 1
                ? 'Your page is a PDF'
                : 'Your pages are one PDF',
            result: document,
            name: name,
            save: _backend.save,
            noteAs: 'Scan',
            source: LibrarySource.scanned,
            detail: pagesCount(_pages.length),
            original: false,
            onBack: _backToPages,
            backLabel: 'Back to the pages',
          ),
      };

  Widget _pagesView(BuildContext context) {
    final full = _pages.length >= maxScanPages;
    return SheetScreen(
      title: '${pagesCount(_pages.length)} scanned',
      actions: [
        LinkButton(
          'Add a page',
          onPressed: picking || full ? null : () => _add(camera: true),
        ),
      ],
      jacket: JacketBar(
        JacketAction('Make PDF', _makePdf),
      ),
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.only(top: Space.sm),
          sliver: SliverGrid.builder(
            gridDelegate: pageGridDelegate(context),
            itemCount: _pages.length,
            itemBuilder: (context, index) => MovablePage(
              index: index,
              onMove: _move,
              child: PageChoice(
                label: '${index + 1}',
                semanticLabel: 'Page ${index + 1}',
                onTap: () => showPageActions(
                  context,
                  index: index,
                  count: _pages.length,
                  onMove: _move,
                  onRemove: _remove,
                ),
                child: MadePage(_pages[index].path),
              ),
            ),
          ),
        ),
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Hint(
                full
                    ? pageLimitMessage
                    : _pages.length == 1
                        ? 'Tap the page to remove it.'
                        : 'Hold and drag to change the order, or tap a page to '
                            'move or remove it.',
                top: Space.xl,
              ),
              if (!full)
                LinkButton(
                  'Add an image instead',
                  onPressed: picking ? null : () => _add(camera: false),
                  alignment: Alignment.centerLeft,
                ),
            ],
          ),
        ),
      ],
    );
  }
}
