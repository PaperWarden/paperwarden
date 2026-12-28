import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../documents/find_backend.dart' show boxesOf;
import '../documents/pdf_tools_backend.dart';
import '../documents/redaction_marks.dart';
import '../documents/viewer_backend.dart';
import '../library/library.dart';
import '../src/rust/api/find.dart';
import '../src/rust/api/probe.dart';
import '../src/rust/api/transform.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/claimed_pointer.dart';
import '../widgets/document_notices.dart';
import '../widgets/tool_status.dart';
import 'find_to_redact_screen.dart';
import 'merge_screen.dart' show formatSize, saveFailedMessage, savedMessage;
import 'pdf_tool_screen.dart' show pdfToolsBackendProvider;
import 'viewer_screen.dart';

/// The page being marked, for tests to draw on.
const redactPageKey = ValueKey('redact-page');

/// A drag shorter than this, in logical pixels each way, is a tap.
const _tapSlop = 8.0;

/// The name offered when saving: "Lease (redacted).pdf".
String redactedFileName(String? picked) {
  var stem = picked ?? 'Document';
  if (stem.toLowerCase().endsWith('.pdf')) {
    stem = stem.substring(0, stem.length - 4);
  }
  if (stem.trim().isEmpty) stem = 'Document';
  return '$stem (redacted).pdf';
}

/// Why the redacted copy was not made, in the user's words.
String redactFailureReason(BridgeErrorKind kind) => switch (kind) {
      BridgeErrorKind.refused =>
        "This file isn't a PDF PaperWarden can open, is protected by a "
            'password, or is too large. If it has a password, remove it '
            'first with Remove password.',
      BridgeErrorKind.unreadable => "PaperWarden couldn't read this file.",
      BridgeErrorKind.timedOut => 'This took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this device for the redacted copy.",
      _ => 'Something went wrong, and nothing was saved. Your file was not '
          'changed.',
    };

const howRedactionWorksMessage = 'Drag over what to remove; tap a box to '
    'take it away. Each page you mark becomes a picture of itself with the '
    'boxes blacked out, so what was under them is gone for good, and the '
    "page's text can no longer be selected or searched. Pages you don't "
    'mark stay as they are.';

const tooManyBoxesMessage = "That's as many boxes as one redaction can "
    'hold. Redact these, then redact the copy again.';

/// What the result says it did: how many boxes on how many pages.
String redactedSummary(int boxes, int pages) {
  final boxWord = boxes == 1 ? 'box' : 'boxes';
  final pageWord = pages == 1 ? 'page' : 'pages';
  return '$boxes $boxWord blacked out on $pages $pageWord. Those pages are '
      'now pictures. Properties such as title and author, which can repeat '
      'what you removed, were removed too.';
}

const elsewhereMessage = 'Bookmarks, attachments and comments on other '
    'pages are kept. Check them with Privacy if they could say the same.';

/// The Redact tool: draw boxes over what to remove, on any pages, and save
/// a redacted copy (roadmap phase 9).
///
/// The boxes go to the isolated service. There, each marked page is drawn
/// by PDFium, the boxes are burnt into the picture, and qpdf puts the
/// picture in place of everything the page had; the result is written only
/// if PDFium finds no text left on those pages. Nothing is just covered up.
class RedactScreen extends ConsumerStatefulWidget {
  const RedactScreen({super.key});

  @override
  ConsumerState<RedactScreen> createState() => _RedactScreenState();
}

sealed class _Phase {
  const _Phase();
}

final class _Choosing extends _Phase {
  const _Choosing();
}

final class _Loading extends _Phase {
  const _Loading(this.cancel);
  final ViewerCancel cancel;
}

final class _Marking extends _Phase {
  const _Marking();
}

final class _Working extends _Phase {
  const _Working(this.cancel);
  final ViewerCancel cancel;
}

final class _Done extends _Phase {
  const _Done(this.result, this.boxes, this.pages);
  final ResultPdf result;
  final int boxes;
  final int pages;
}

final class _Failed extends _Phase {
  const _Failed(this.title, this.message, this.back);
  final String title;
  final String message;
  final _Phase back;
}

class _RedactScreenState extends ConsumerState<RedactScreen> {
  _Phase _phase = const _Choosing();
  PickedPdf? _file;
  var _picking = false;
  var _saving = false;

  var _pageCount = 0;
  var _page = 1;
  PageImage? _pageImage;
  ViewerCancel? _pageCancel;
  var _pageFailed = false;

  var _marks = RedactionMarks();

  /// The box being drawn, in fractions of the page.
  Offset? _from;
  Offset? _to;

  late final PdfToolsBackend _backend;
  late final ViewerBackend _viewer;

  @override
  void initState() {
    super.initState();
    _backend = ref.read(pdfToolsBackendProvider);
    _viewer = ref.read(viewerBackendProvider);
  }

  @override
  void dispose() {
    _leave(_phase);
    _clearPage();
    _file?.release();
    super.dispose();
  }

  void _leave(_Phase phase) {
    switch (phase) {
      case _Loading(:final cancel) || _Working(:final cancel):
        cancel.cancel();
      case _Done(:final result):
        _backend.discard(result);
      default:
        break;
    }
  }

  void _clearPage() {
    _pageCancel?.cancel();
    _pageCancel = null;
    _pageImage?.dispose();
    _pageImage = null;
    _pageFailed = false;
  }

  void _show(String message) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  Future<void> _pick() async {
    setState(() => _picking = true);
    final result = await ref.read(documentPickerProvider).pick();
    if (!mounted) {
      if (result is PickedPdf) result.release();
      return;
    }
    setState(() => _picking = false);
    switch (result) {
      case PickedPdf():
        _leave(_phase);
        _clearPage();
        _file?.release();
        _file = result;
        _marks = RedactionMarks();
        await _open(result);
      case PickCancelled():
        break;
      case PickFailed(:final reason):
        _show(pickFailureMessage(reason));
    }
  }

  /// Draws page 1, which tells how many pages there are.
  Future<void> _open(PickedPdf file) async {
    final cancel = ViewerCancel();
    setState(() => _phase = _Loading(cancel));
    _Phase next;
    try {
      final first = await _render(file, 1, cancel);
      if (!mounted || !identical(_file, file) || cancel.isCancelled) {
        first.dispose();
        return;
      }
      _pageCount = first.pageCount;
      _pageImage = first;
      _page = 1;
      next = const _Marking();
    } on BridgeError catch (error) {
      if (!mounted || !identical(_file, file) || cancel.isCancelled) return;
      next = _Failed(
        "Couldn't open this PDF",
        redactFailureReason(error.kind),
        const _Choosing(),
      );
    }
    if (!mounted) return;
    setState(() => _phase = next);
  }

  Future<PageImage> _render(PickedPdf file, int page, ViewerCancel cancel) {
    final view = MediaQuery.sizeOf(context);
    final ratio = MediaQuery.devicePixelRatioOf(context);
    return _viewer.render(
      file.path,
      page: page - 1,
      maxWidth: (view.width * ratio).round(),
      maxHeight: (view.height * 0.6 * ratio).round(),
      cancel: cancel,
    );
  }

  Future<void> _showPage(int page) async {
    final file = _file;
    if (file == null) return;
    _clearPage();
    final cancel = ViewerCancel();
    setState(() {
      _page = page;
      _pageCancel = cancel;
      _from = null;
      _to = null;
    });
    try {
      final image = await _render(file, page, cancel);
      if (!mounted || cancel.isCancelled || _page != page) {
        image.dispose();
        return;
      }
      setState(() {
        _pageImage = image;
        _pageCancel = null;
      });
    } on BridgeError {
      if (!mounted || cancel.isCancelled) return;
      setState(() {
        _pageFailed = true;
        _pageCancel = null;
      });
    }
  }

  Offset _fraction(Offset position, Size page) => Offset(
        (position.dx / page.width).clamp(0.0, 1.0),
        (position.dy / page.height).clamp(0.0, 1.0),
      );

  void _finishBox(Size page) {
    final from = _from;
    final to = _to;
    setState(() {
      _from = null;
      _to = null;
    });
    if (from == null || to == null) return;
    final box = Rect.fromPoints(from, to);
    final tapped = box.width * page.width < _tapSlop &&
        box.height * page.height < _tapSlop;
    if (tapped) {
      setState(() => _marks.removeAt(_page, from));
      return;
    }
    if (!_marks.add(_page, box)) {
      _show(tooManyBoxesMessage);
      return;
    }
    setState(() {});
  }

  /// Searches the text and marks what the user chooses. The boxes can be
  /// taken away or added to like any other.
  Future<void> _find() async {
    final file = _file;
    if (file == null) return;
    final finds = await Navigator.of(context).push(
      MaterialPageRoute<List<PdfFind>>(
        builder: (_) => FindToRedactScreen(path: file.path),
      ),
    );
    if (!mounted || finds == null || finds.isEmpty) return;
    final fitted = _marks.addAll([
      for (final find in finds)
        for (final box in boxesOf(find)) (find.page, box),
    ]);
    setState(() {});
    if (!fitted) _show(tooManyBoxesMessage);
    if (_marks.on(_page).isEmpty) await _showPage(finds.first.page);
  }

  Future<void> _run() async {
    final file = _file;
    if (file == null || _marks.isEmpty) return;
    final boxes = _marks.count;
    final pages = _marks.pages.length;
    final cancel = ViewerCancel();
    setState(() => _phase = _Working(cancel));
    _Phase next;
    try {
      final result = await _backend.transform(
        file.path,
        PdfTransform(
          kind: PdfTransformKind.redact,
          quarterTurns: 0,
          firstPage: 1,
          password: '',
          ownerPassword: '',
          compressLevel: PdfCompressLevel.balanced,
          clean: noClean,
          order: noOrder,
          redaction: _marks.toRedaction(),
        ),
        cancel,
      );
      next = _Done(result, boxes, pages);
    } on BridgeError catch (error) {
      next = error.kind == BridgeErrorKind.cancelled
          ? const _Marking()
          : _Failed(
              "Couldn't redact this PDF",
              redactFailureReason(error.kind),
              const _Marking(),
            );
    }
    if (!mounted) {
      _leave(next);
      return;
    }
    setState(() => _phase = next);
  }

  Future<void> _save(ResultPdf result) async {
    setState(() => _saving = true);
    String? message;
    try {
      if (await _backend.save(result, redactedFileName(_file?.name))) {
        message = savedMessage;
        noteSaved(ref, 'Redact', redactedFileName(_file?.name));
      }
    } on PlatformException {
      message = saveFailedMessage;
    }
    if (!mounted) return;
    setState(() => _saving = false);
    if (message != null) _show(message);
  }

  void _view(ResultPdf result) => Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => ViewerScreen(
            path: result.path,
            name: redactedFileName(_file?.name),
          ),
        ),
      );

  void _go(_Phase phase) {
    _leave(_phase);
    setState(() => _phase = phase);
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final phase = _phase;
    return Scaffold(
      backgroundColor: palette.background,
      appBar: AppBar(title: const Text('Redact')),
      body: SafeArea(
        child: switch (phase) {
          _Choosing() => _choosing(context),
          _Loading(:final cancel) => ToolStatus(
              busy: true,
              title: 'Opening…',
              action: TextButton(
                style: TextButton.styleFrom(foregroundColor: palette.text),
                onPressed: () {
                  cancel.cancel();
                  setState(() => _phase = const _Choosing());
                },
                child: const Text('Cancel'),
              ),
            ),
          _Marking() => _marking(context),
          _Working(:final cancel) => ToolStatus(
              busy: true,
              title: 'Redacting…',
              body: 'Each marked page is redrawn as a picture.',
              action: TextButton(
                style: TextButton.styleFrom(foregroundColor: palette.text),
                onPressed: cancel.cancel,
                child: const Text('Cancel'),
              ),
            ),
          _Done(:final result, :final boxes, :final pages) =>
            _done(context, result, boxes, pages),
          _Failed(:final title, :final message, :final back) => ToolStatus(
              icon: Icons.error_outline,
              title: title,
              body: message,
              action: OutlinedButton(
                onPressed: () => _go(back),
                child: const Text('Back'),
              ),
            ),
        },
      ),
    );
  }

  Widget _buttons(List<Widget> buttons) => Padding(
        padding: const EdgeInsets.all(Space.lg),
        child: Row(
          children: [
            for (final (index, button) in buttons.indexed) ...[
              if (index > 0) const SizedBox(width: Space.md),
              Expanded(child: button),
            ],
          ],
        ),
      );

  Widget _choosing(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(Space.lg),
            children: [
              Text(
                'Choose a PDF and black out what others must not see: names, '
                'numbers, signatures. What you redact is removed from the '
                'new file for good, not just covered. The original is not '
                'changed.',
                style: text.bodyMedium?.copyWith(color: palette.textSecondary),
              ),
              const SizedBox(height: Space.xl),
              Icon(
                Icons.format_strikethrough,
                size: 48,
                color: palette.textSecondary,
              ),
            ],
          ),
        ),
        _buttons([
          OutlinedButton.icon(
            onPressed: _picking ? null : _pick,
            icon: const Icon(Icons.folder_open),
            label: const Text('Choose PDF'),
          ),
        ]),
      ],
    );
  }

  Widget _marking(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final image = _pageImage;
    final count = _marks.count;
    final pages = _marks.pages.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(Space.lg),
            children: [
              Text(
                howRedactionWorksMessage,
                style: text.bodySmall?.copyWith(color: palette.textSecondary),
              ),
              const SizedBox(height: Space.sm),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  onPressed: _find,
                  icon: const Icon(Icons.manage_search),
                  label: const Text('Find text to redact'),
                ),
              ),
              const SizedBox(height: Space.sm),
              Center(
                child: image == null
                    ? SizedBox(
                        height: 240,
                        child: Center(
                          child: _pageFailed
                              ? const Text("This page couldn't be shown.")
                              : const CircularProgressIndicator(),
                        ),
                      )
                    : _pageWithBoxes(context, image),
              ),
              const SizedBox(height: Space.sm),
              Row(
                children: [
                  IconButton(
                    tooltip: 'Previous page',
                    onPressed: _page > 1 ? () => _showPage(_page - 1) : null,
                    icon: const Icon(Icons.chevron_left),
                  ),
                  Expanded(
                    child: Text(
                      'Page $_page of $_pageCount',
                      textAlign: TextAlign.center,
                      style: text.titleSmall,
                    ),
                  ),
                  IconButton(
                    tooltip: 'Next page',
                    onPressed:
                        _page < _pageCount ? () => _showPage(_page + 1) : null,
                    icon: const Icon(Icons.chevron_right),
                  ),
                ],
              ),
              Row(
                children: [
                  Expanded(
                    child: Semantics(
                      liveRegion: true,
                      child: Text(
                        count == 0
                            ? 'No boxes yet'
                            : '$count ${count == 1 ? 'box' : 'boxes'} on '
                                '$pages ${pages == 1 ? 'page' : 'pages'}',
                        style: text.bodyMedium,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: count == 0 ? null : () => setState(_marks.undo),
                    icon: const Icon(Icons.undo),
                    label: const Text('Undo'),
                  ),
                ],
              ),
            ],
          ),
        ),
        _buttons([
          FilledButton.icon(
            onPressed: count == 0 ? null : _run,
            icon: const Icon(Icons.format_strikethrough),
            label: const Text('Redact'),
          ),
        ]),
      ],
    );
  }

  Widget _pageWithBoxes(BuildContext context, PageImage image) {
    final palette = context.palette;
    return LayoutBuilder(builder: (context, constraints) {
      final aspect = image.image.width / image.image.height;
      var width = constraints.maxWidth;
      var height = width / aspect;
      final most = MediaQuery.sizeOf(context).height * 0.55;
      if (height > most) {
        height = most;
        width = height * aspect;
      }
      final page = Size(width, height);
      Rect onPage(Rect box) => Rect.fromLTRB(
            box.left * width,
            box.top * height,
            box.right * width,
            box.bottom * height,
          );
      final from = _from;
      final to = _to;
      return SizedBox(
        width: width,
        height: height,
        child: ClaimedPointer(
          key: redactPageKey,
          onDown: (position) => setState(() {
            _from = _fraction(position, page);
            _to = _from;
          }),
          onMove: (_, position) =>
              setState(() => _to = _fraction(position, page)),
          onUp: (_) => _finishBox(page),
          child: Stack(
            children: [
              Positioned.fill(
                child: Semantics(
                  label: 'Page $_page. Drag over what to redact.',
                  image: true,
                  child: RawImage(image: image.image, fit: BoxFit.fill),
                ),
              ),
              for (final box in _marks.on(_page))
                Positioned.fromRect(
                  rect: onPage(box),
                  child: Semantics(
                    label: 'A box to redact. Tap to take it away.',
                    child: const ColoredBox(color: Color(0xFF000000)),
                  ),
                ),
              if (from != null && to != null)
                Positioned.fromRect(
                  rect: onPage(Rect.fromPoints(from, to)),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: const Color(0x99000000),
                      border: Border.all(color: palette.accent, width: 1.5),
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
    });
  }

  Widget _done(BuildContext context, ResultPdf result, int boxes, int pages) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    return ListView(
      padding: const EdgeInsets.all(Space.lg),
      children: [
        Icon(Icons.check_circle_outline, size: 48, color: palette.accent),
        const SizedBox(height: Space.md),
        Semantics(
          liveRegion: true,
          child: Text(
            'Your redacted PDF is ready',
            textAlign: TextAlign.center,
            style: text.titleLarge?.copyWith(color: palette.text),
          ),
        ),
        const SizedBox(height: Space.xs),
        Text(
          '${redactedSummary(boxes, pages)}\n\n${formatSize(result.bytes)}. '
          'Save it to keep it: it is deleted when you leave this screen.',
          textAlign: TextAlign.center,
          style: text.bodyMedium?.copyWith(color: palette.textSecondary),
        ),
        const SizedBox(height: Space.sm),
        Text(
          elsewhereMessage,
          textAlign: TextAlign.center,
          style: text.bodySmall?.copyWith(color: palette.textSecondary),
        ),
        if (result.notices.isNotEmpty) ...[
          const SizedBox(height: Space.lg),
          DocumentNotices(result.notices),
        ],
        const SizedBox(height: Space.xl),
        FilledButton.icon(
          onPressed: _saving ? null : () => _save(result),
          icon: const Icon(Icons.save_alt),
          label: const Text('Save to device'),
        ),
        const SizedBox(height: Space.sm),
        OutlinedButton.icon(
          onPressed: () => _view(result),
          icon: const Icon(Icons.visibility_outlined),
          label: const Text('View'),
        ),
        const SizedBox(height: Space.sm),
        TextButton(
          style: TextButton.styleFrom(foregroundColor: palette.text),
          onPressed: () => _go(const _Marking()),
          child: const Text('Back'),
        ),
      ],
    );
  }
}
