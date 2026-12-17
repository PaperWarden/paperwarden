import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../documents/pdf_tools_backend.dart';
import '../documents/privacy_backend.dart';
import '../documents/signature_ink.dart';
import '../documents/viewer_backend.dart';
import '../src/rust/api/probe.dart';
import '../src/rust/api/transform.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/document_notices.dart';
import '../widgets/tool_status.dart';
import 'merge_screen.dart' show formatSize, saveFailedMessage, savedMessage;
import 'pdf_tool_screen.dart' show pdfToolsBackendProvider;
import 'privacy_screen.dart' show privacyBackendProvider;
import 'viewer_screen.dart';

/// The pen's width on the pad, in logical pixels. The box measured around
/// the strokes is grown by half of it, so a dot at the edge stays whole.
const padPen = 3.0;

/// The signature on the page, for tests to drag.
const signatureBoxKey = ValueKey('signature-box');

/// The name offered when saving: "Lease (signed).pdf".
String signedFileName(String? picked) {
  var stem = picked ?? 'Document';
  if (stem.toLowerCase().endsWith('.pdf')) {
    stem = stem.substring(0, stem.length - 4);
  }
  if (stem.trim().isEmpty) stem = 'Document';
  return '$stem (signed).pdf';
}

/// Why the signed copy was not made, in the user's words.
String signFailureReason(BridgeErrorKind kind) => switch (kind) {
      BridgeErrorKind.refused =>
        "This file isn't a PDF PaperWarden can open, is protected by a "
            'password, or is too large. If it has a password, remove it '
            'first with Remove password.',
      BridgeErrorKind.unreadable => "PaperWarden couldn't read this file.",
      BridgeErrorKind.timedOut => 'This took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this device for the signed copy.",
      _ => 'Something went wrong. Your file was not changed.',
    };

const visibleOnlyMessage = 'This adds a picture of your handwriting to the '
    'page, drawn as lines. It is not a digital signature that proves who '
    'signed.';

const alreadySignedMessage = 'This PDF is digitally signed. Adding your '
    'signature makes a new file, which is no longer digitally signed.';

const tooManyStrokesMessage = "That's as much as a signature can hold. Clear "
    'it to start again.';

/// The Sign tool: draw a signature with a finger, place it on a page, and
/// save a signed copy.
///
/// The signature is sent to the isolated service as strokes, which qpdf
/// adds to the page's content as lines. Nothing is decoded, and the drawing
/// is not kept anywhere once the screen closes.
class SignScreen extends ConsumerStatefulWidget {
  const SignScreen({super.key});

  @override
  ConsumerState<SignScreen> createState() => _SignScreenState();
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

final class _Drawing extends _Phase {
  const _Drawing();
}

final class _Placing extends _Phase {
  const _Placing();
}

final class _Working extends _Phase {
  const _Working(this.cancel);
  final ViewerCancel cancel;
}

final class _Done extends _Phase {
  const _Done(this.result);
  final ResultPdf result;
}

final class _Failed extends _Phase {
  const _Failed(this.title, this.message, this.back);
  final String title;
  final String message;
  final _Phase back;
}

class _SignScreenState extends ConsumerState<SignScreen> {
  _Phase _phase = const _Choosing();
  PickedPdf? _file;
  var _picking = false;
  var _saving = false;

  var _pageCount = 0;
  var _signedAlready = false;

  // The drawing.
  final _strokes = <List<Offset>>[];
  var _ink = PdfInk.blue;

  // The placement.
  var _page = 1;
  PageImage? _pageImage;
  ViewerCancel? _pageCancel;
  var _pageFailed = false;

  /// Left and top of the signature, as fractions of the page as shown.
  var _left = 0.55;
  var _top = 0.8;

  /// The signature's width, as a fraction of the page's width.
  var _size = 0.35;

  late final PdfToolsBackend _backend;
  late final ViewerBackend _viewer;
  late final PrivacyBackend _privacy;

  @override
  void initState() {
    super.initState();
    _backend = ref.read(pdfToolsBackendProvider);
    _viewer = ref.read(viewerBackendProvider);
    _privacy = ref.read(privacyBackendProvider);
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

  DrawnSignature get _drawn => DrawnSignature(_strokes);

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
        await _open(result);
      case PickCancelled():
        break;
      case PickFailed(:final reason):
        _show(pickFailureMessage(reason));
    }
  }

  /// Draws page 1, which tells how many pages there are, and checks whether
  /// the PDF is digitally signed.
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
      _signedAlready = await _isSigned(file, cancel);
      next = _strokes.isEmpty ? const _Drawing() : const _Placing();
    } on BridgeError catch (error) {
      if (!mounted || !identical(_file, file) || cancel.isCancelled) return;
      next = _Failed(
        "Couldn't open this PDF",
        signFailureReason(error.kind),
        const _Choosing(),
      );
    }
    if (!mounted) return;
    setState(() => _phase = next);
  }

  Future<bool> _isSigned(PickedPdf file, ViewerCancel cancel) async {
    try {
      final inspection = await _privacy.inspect(file.path, cancel);
      return inspection.hidden.contains(PdfHiddenData.signature);
    } on BridgeError {
      return false;
    }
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

  /// The signature's height as a fraction of the page's, for [page]'s size.
  double _heightFor(Size page) {
    final aspect = _drawn.aspectRatio(margin: padPen / 2);
    return (_size * page.width / aspect) / page.height;
  }

  /// Keeps the signature on the page.
  void _clamp(Size page) {
    final height = _heightFor(page);
    if (height > 1) _size = _size / height;
    _left = _left.clamp(0.0, 1 - _size);
    _top = _top.clamp(0.0, 1 - _heightFor(page).clamp(0.0, 1.0));
  }

  Future<void> _run(Size page) async {
    final file = _file;
    if (file == null) return;
    _clamp(page);
    final signature = signatureFor(
      _drawn,
      page: _page,
      place: SignaturePlace(_left, _top, _size, _heightFor(page)),
      ink: _ink,
      margin: padPen / 2,
    );
    if (signature == null) {
      _show(tooManyStrokesMessage);
      return;
    }
    final cancel = ViewerCancel();
    setState(() => _phase = _Working(cancel));
    _Phase next;
    try {
      final result = await _backend.transform(
        file.path,
        PdfTransform(
          kind: PdfTransformKind.sign,
          quarterTurns: 0,
          firstPage: 1,
          password: '',
          ownerPassword: '',
          compressLevel: PdfCompressLevel.balanced,
          clean: noClean,
          order: noOrder,
          signature: signature,
        ),
        cancel,
      );
      next = _Done(result);
    } on BridgeError catch (error) {
      next = error.kind == BridgeErrorKind.cancelled
          ? const _Placing()
          : _Failed(
              "Couldn't sign this PDF",
              signFailureReason(error.kind),
              const _Placing(),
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
      if (await _backend.save(result, signedFileName(_file?.name))) {
        message = savedMessage;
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
            name: signedFileName(_file?.name),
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
      appBar: AppBar(title: const Text('Sign')),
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
          _Drawing() => _drawing(context),
          _Placing() => _placing(context),
          _Working(:final cancel) => ToolStatus(
              busy: true,
              title: 'Signing…',
              action: TextButton(
                style: TextButton.styleFrom(foregroundColor: palette.text),
                onPressed: cancel.cancel,
                child: const Text('Cancel'),
              ),
            ),
          _Done(:final result) => _done(context, result),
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
                'Choose a PDF, draw your signature with your finger and '
                'place it on a page. The result is a new PDF; the original '
                'is not changed, and your signature is not kept.',
                style: text.bodyMedium?.copyWith(color: palette.textSecondary),
              ),
              const SizedBox(height: Space.xl),
              Icon(Icons.draw_outlined, size: 48, color: palette.textSecondary),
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

  Widget _inkChoice() => SegmentedButton<PdfInk>(
        segments: const [
          ButtonSegment(value: PdfInk.blue, label: Text('Blue')),
          ButtonSegment(value: PdfInk.black, label: Text('Black')),
        ],
        selected: {_ink},
        onSelectionChanged: (choice) => setState(() => _ink = choice.single),
      );

  Widget _drawing(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final full = _strokes.length >= maxSignatureStrokes;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(Space.lg),
            children: [
              Text('Draw your signature', style: text.titleMedium),
              const SizedBox(height: Space.xs),
              Text(
                visibleOnlyMessage,
                style: text.bodySmall?.copyWith(color: palette.textSecondary),
              ),
              const SizedBox(height: Space.md),
              AspectRatio(
                aspectRatio: 2,
                child: SignaturePad(
                  strokes: _strokes,
                  color: _inkColor(_ink),
                  enabled: !full,
                  onChanged: () => setState(() {}),
                ),
              ),
              if (full) ...[
                const SizedBox(height: Space.sm),
                Text(tooManyStrokesMessage, style: text.bodySmall),
              ],
              const SizedBox(height: Space.md),
              Row(
                children: [
                  Expanded(child: _inkChoice()),
                  const SizedBox(width: Space.md),
                  IconButton(
                    tooltip: 'Undo',
                    onPressed: _strokes.isEmpty
                        ? null
                        : () => setState(_strokes.removeLast),
                    icon: const Icon(Icons.undo),
                  ),
                  TextButton(
                    onPressed: _strokes.isEmpty
                        ? null
                        : () => setState(_strokes.clear),
                    child: const Text('Clear'),
                  ),
                ],
              ),
            ],
          ),
        ),
        _buttons([
          FilledButton.icon(
            onPressed: _drawn.isEmpty
                ? null
                : () => setState(() => _phase = const _Placing()),
            icon: const Icon(Icons.arrow_forward),
            label: const Text('Place on page'),
          ),
        ]),
      ],
    );
  }

  Widget _placing(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final image = _pageImage;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(Space.lg),
            children: [
              Text(
                'Drag your signature where it goes.',
                style: text.bodyMedium?.copyWith(color: palette.textSecondary),
              ),
              if (_signedAlready) ...[
                const SizedBox(height: Space.sm),
                Text(alreadySignedMessage, style: text.bodySmall),
              ],
              const SizedBox(height: Space.md),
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
                    : _pageWithSignature(context, image),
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
                  Text('Size', style: text.bodyMedium),
                  Expanded(
                    child: Slider(
                      value: _size,
                      min: 0.1,
                      max: 0.9,
                      label: 'Signature size',
                      onChanged: (value) => setState(() => _size = value),
                    ),
                  ),
                ],
              ),
              _inkChoice(),
            ],
          ),
        ),
        _buttons([
          OutlinedButton.icon(
            onPressed: () => setState(() => _phase = const _Drawing()),
            icon: const Icon(Icons.edit_outlined),
            label: const Text('Redraw'),
          ),
          FilledButton.icon(
            onPressed: image == null
                ? null
                : () => _run(Size(
                      image.image.width.toDouble(),
                      image.image.height.toDouble(),
                    )),
            icon: const Icon(Icons.check),
            label: const Text('Sign'),
          ),
        ]),
      ],
    );
  }

  Widget _pageWithSignature(BuildContext context, PageImage image) {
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
      _clamp(page);
      final box =
          SignaturePlace(_left, _top, _size, _heightFor(page)).toRect(page);
      return SizedBox(
        width: width,
        height: height,
        child: Stack(
          children: [
            Positioned.fill(
              child: Semantics(
                label: 'Page $_page',
                image: true,
                child: RawImage(image: image.image, fit: BoxFit.fill),
              ),
            ),
            Positioned.fromRect(
              rect: box,
              child: Semantics(
                label: 'Your signature. Drag to move it.',
                child: ClaimedPointer(
                  key: signatureBoxKey,
                  onMove: (delta, _) => setState(() {
                    _left += delta.dx / width;
                    _top += delta.dy / height;
                    _clamp(page);
                  }),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      border: Border.all(color: palette.accent, width: 1.5),
                      color: palette.accent.withAlpha(20),
                    ),
                    child: CustomPaint(
                      painter: _SignaturePainter(
                        _drawn,
                        _inkColor(_ink),
                        fit: true,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    });
  }

  Widget _done(BuildContext context, ResultPdf result) {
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
            'Your signed PDF is ready',
            textAlign: TextAlign.center,
            style: text.titleLarge?.copyWith(color: palette.text),
          ),
        ),
        const SizedBox(height: Space.xs),
        Text(
          '${formatSize(result.bytes)}. Save it to keep it: it is deleted '
          'when you leave this screen.',
          textAlign: TextAlign.center,
          style: text.bodyMedium?.copyWith(color: palette.textSecondary),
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
          onPressed: () => _go(const _Placing()),
          child: const Text('Back'),
        ),
      ],
    );
  }
}

Color _inkColor(PdfInk ink) => switch (ink) {
      PdfInk.black => const Color(0xFF000000),
      PdfInk.blue => const Color(0xFF0D268C),
    };

/// Takes the first finger that touches [child] for itself, at once, so a
/// list around it doesn't scroll instead, and reports where it goes: as it
/// starts ([onDown]), each move ([onMove], with the step and the position)
/// and as it lifts. Other fingers are ignored while it is down.
class ClaimedPointer extends StatefulWidget {
  const ClaimedPointer({
    super.key,
    required this.child,
    this.onDown,
    this.onMove,
    this.enabled = true,
  });

  final Widget child;
  final void Function(Offset position)? onDown;
  final void Function(Offset delta, Offset position)? onMove;
  final bool enabled;

  @override
  State<ClaimedPointer> createState() => _ClaimedPointerState();
}

class _ClaimedPointerState extends State<ClaimedPointer> {
  int? _pointer;

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return widget.child;
    return RawGestureDetector(
      behavior: HitTestBehavior.opaque,
      gestures: {
        // Wins the gesture arena as the finger lands: nothing else, the
        // list's scrolling included, gets this finger.
        EagerGestureRecognizer:
            GestureRecognizerFactoryWithHandlers<EagerGestureRecognizer>(
          EagerGestureRecognizer.new,
          (_) {},
        ),
      },
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (event) {
          if (_pointer != null) return;
          _pointer = event.pointer;
          widget.onDown?.call(event.localPosition);
        },
        onPointerMove: (event) {
          if (event.pointer != _pointer) return;
          widget.onMove?.call(event.localDelta, event.localPosition);
        },
        onPointerUp: (event) {
          if (event.pointer == _pointer) _pointer = null;
        },
        onPointerCancel: (event) {
          if (event.pointer == _pointer) _pointer = null;
        },
        child: widget.child,
      ),
    );
  }
}

/// Where a finger draws a signature.
class SignaturePad extends StatelessWidget {
  const SignaturePad({
    super.key,
    required this.strokes,
    required this.color,
    required this.onChanged,
    this.enabled = true,
  });

  /// Changed in place as the finger draws.
  final List<List<Offset>> strokes;
  final Color color;
  final VoidCallback onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return Semantics(
      label: 'Signature pad. Draw your signature here.',
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: const Color(0xFFFFFFFF),
          border: Border.all(color: palette.textSecondary.withAlpha(90)),
          borderRadius: BorderRadius.circular(Radii.control),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(Radii.control),
          child: ClaimedPointer(
            enabled: enabled,
            // A touch alone is a dot; moving draws the stroke.
            onDown: (position) {
              strokes.add([position]);
              onChanged();
            },
            onMove: (_, position) {
              if (strokes.isEmpty) return;
              strokes.last.add(position);
              onChanged();
            },
            child: CustomPaint(
              painter: _SignaturePainter(DrawnSignature(strokes), color),
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ),
    );
  }
}

/// Draws strokes as they were drawn, or, with [fit], scaled to fill the
/// space the way the PDF will show them.
class _SignaturePainter extends CustomPainter {
  _SignaturePainter(this.signature, this.color, {this.fit = false})
      : _points = signature.strokes.fold(0, (n, s) => n + s.length);

  final DrawnSignature signature;
  final Color color;
  final bool fit;
  final int _points;

  @override
  void paint(Canvas canvas, Size size) {
    var transform = (Offset point) => point;
    var pen = padPen;
    if (fit) {
      final box = signature.bounds(margin: padPen / 2);
      if (box == null) return;
      final scale = size.width / box.width;
      transform = (point) => Offset(
            (point.dx - box.left) / box.width * size.width,
            (point.dy - box.top) / box.height * size.height,
          );
      pen = (padPen * scale).clamp(0.5, 8.0);
    }
    final paint = Paint()
      ..color = color
      ..strokeWidth = pen
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..style = PaintingStyle.stroke;
    for (final stroke in signature.strokes) {
      if (stroke.isEmpty) continue;
      if (stroke.length == 1) {
        final dot = transform(stroke.single);
        canvas.drawLine(dot, dot, paint);
        continue;
      }
      final path = ui.Path();
      final first = transform(stroke.first);
      path.moveTo(first.dx, first.dy);
      for (final point in stroke.skip(1)) {
        final next = transform(point);
        path.lineTo(next.dx, next.dy);
      }
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(_SignaturePainter old) =>
      old.color != color ||
      old._points != _points ||
      !identical(old.signature.strokes, signature.strokes) ||
      old.fit != fit;
}
