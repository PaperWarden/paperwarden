import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_picker.dart';
import '../documents/pdf_tools_backend.dart';
import '../documents/privacy_backend.dart';
import '../documents/signature_ink.dart';
import '../documents/viewer_backend.dart';
import '../src/rust/api/probe.dart';
import '../src/rust/api/transform.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/claimed_pointer.dart';
import '../widgets/document_pages.dart';
import '../widgets/file_picking.dart';
import '../widgets/jacket.dart';
import '../widgets/paper.dart';
import '../widgets/screens.dart';
import '../widgets/tool_drawing.dart';
import '../widgets/tool_layouts.dart';
import 'pdf_tool_screen.dart' show pdfToolsBackendProvider;
import 'privacy_screen.dart' show privacyBackendProvider;
import 'viewer_screen.dart' show PageStore, renderBox, viewerBackendProvider;

/// The pen's width on the pad, in logical pixels. The box measured around
/// the strokes is grown by half of it, so a dot at the edge stays whole.
const padPen = 3.0;

/// The signature's width, in fractions of the page's.
const leastSize = 0.1;
const mostSize = 0.9;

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
            'first with the Password tool.',
      BridgeErrorKind.unreadable => "PaperWarden couldn't read this file.",
      BridgeErrorKind.timedOut => 'This took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this phone for the signed copy.",
      _ => 'Something went wrong. Your file was not changed.',
    };

const visibleOnlyMessage =
    'This is a picture of your handwriting, not a digital certificate.';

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
  const SignScreen({super.key, this.file});

  /// The PDF to start with, in place of asking for one.
  final PickedPdf? file;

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

class _SignScreenState extends ConsumerState<SignScreen> with PicksFile {
  _Phase _phase = const _Choosing();
  PickedPdf? _file;

  var _signedAlready = false;

  // The drawing.
  final _strokes = <List<Offset>>[];
  var _ink = PdfInk.blue;

  // The placement.
  PageStore? _store;
  var _page = 1;

  /// How large [_page] was last shown.
  Size? _pageSize;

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
  void didChangeDependencies() {
    super.didChangeDependencies();
    final file = widget.file;
    if (_file != null || file == null) return;
    _file = file;
    _open(file);
  }

  @override
  void dispose() {
    _leave(_phase);
    _store?.dispose();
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

  DrawnSignature get _drawn => DrawnSignature(_strokes);

  Future<void> _pick() async {
    final file = await pickFile();
    if (file == null) return;
    _leave(_phase);
    _file?.release();
    _file = file;
    await _open(file);
  }

  /// Draws page 1, which tells how many pages there are, and checks whether
  /// the PDF is digitally signed.
  Future<void> _open(PickedPdf file) async {
    final cancel = ViewerCancel();
    setState(() => _phase = _Loading(cancel));
    _Phase next;
    try {
      final store = await PageStore.open(
        _viewer,
        file.path,
        box: renderBox(context),
        cancel: cancel,
      );
      if (!mounted || !identical(_file, file) || cancel.isCancelled) {
        store.dispose();
        return;
      }
      _store?.dispose();
      _store = store;
      _page = 1;
      _pageSize = null;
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
    if (!mounted || cancel.isCancelled) return;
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

  /// Puts the middle of the signature at [position] on [page].
  void _place(int page, Offset position, Size size) => setState(() {
        _page = page;
        _pageSize = size;
        _left = position.dx / size.width - _size / 2;
        _top = position.dy / size.height - _heightFor(size) / 2;
        _clamp(size);
      });

  /// Moves the corner that is at the [right] and the [bottom], or not, by
  /// [dx]; the opposite one stays.
  void _resize(Size page, double dx,
      {required bool right, required bool bottom}) {
    final from = Rect.fromLTWH(_left, _top, _size, _heightFor(page));
    final room = right ? 1 - from.left : from.right;
    _size = (_size + (right ? dx : -dx) / page.width)
        .clamp(leastSize, math.min(mostSize, room));
    if (!right) _left = from.right - _size;
    if (!bottom) _top = from.bottom - _heightFor(page);
    _clamp(page);
  }

  Future<void> _run() async {
    final file = _file;
    final page = _pageSize;
    if (file == null || page == null) return;
    _clamp(page);
    final signature = signatureFor(
      _drawn,
      page: _page,
      place: SignaturePlace(_left, _top, _size, _heightFor(page)),
      ink: _ink,
      margin: padPen / 2,
    );
    if (signature == null) {
      say(context, tooManyStrokesMessage);
      return;
    }
    final cancel = ViewerCancel();
    setState(() => _phase = _Working(cancel));
    _Phase next;
    try {
      final result = await _backend.transform(
        file.path,
        pdfTransform(PdfTransformKind.sign, signature: signature),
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

  void _go(_Phase phase) {
    _leave(_phase);
    setState(() => _phase = phase);
  }

  @override
  Widget build(BuildContext context) => AsksBeforeLosing(
        edited: () => _phase is! _Done && _strokes.isNotEmpty,
        message: 'The signature you drew will be lost.',
        child: switch (_phase) {
          _Choosing() => ToolStart(
              title: 'Sign',
              message: 'Draw your signature with a finger and place it on a '
                  'page. It is not stored anywhere.',
              drawing: ToolDrawing.sign,
              action: JacketAction('Choose PDF', picking ? null : _pick),
            ),
          _Loading(:final cancel) => ToolWorking(
              tool: 'Sign',
              status: 'Opening…',
              onCancel: () {
                cancel.cancel();
                setState(() => _phase = const _Choosing());
              },
            ),
          _Drawing() => _drawing(context),
          _Placing() => _placing(context),
          _Working(:final cancel) => ToolWorking(
              tool: 'Sign',
              status: 'Signing…',
              path: _file?.path,
              onCancel: cancel.cancel,
            ),
          _Done(:final result) => ToolDone(
              tool: 'Sign',
              title: 'Your PDF is signed',
              result: result,
              name: signedFileName(_file?.name),
              save: _backend.save,
              noteAs: 'Sign',
              onBack: () => _go(const _Placing()),
              backLabel: 'Move the signature',
            ),
          _Failed(:final title, :final message, :final back) => ToolStart(
              title: title,
              message: message,
              drawing: ToolDrawing.sign,
              failed: true,
              action: JacketAction('Back', () => _go(back)),
            ),
        },
      );

  Widget _drawing(BuildContext context) {
    final full = _strokes.length >= maxSignatureStrokes;
    return SheetScreen(
      title: 'Draw your signature',
      padded: false,
      actions: [
        IconButton(
          tooltip: 'Undo',
          icon: const Icon(Icons.undo),
          onPressed:
              _strokes.isEmpty ? null : () => setState(_strokes.removeLast),
        ),
        LinkButton(
          'Clear',
          onPressed: _strokes.isEmpty ? null : () => setState(_strokes.clear),
        ),
      ],
      jacket: JacketBar(
        JacketAction(
          'Place it',
          _drawn.isEmpty
              ? null
              : () => setState(() => _phase = const _Placing()),
        ),
      ),
      children: [
        SizedBox(
          height: 256,
          child: SignaturePad(
            strokes: _strokes,
            color: _inkColor(_ink),
            enabled: !full,
            onChanged: () => setState(() {}),
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: Space.xl),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (full) const Mistake(tooManyStrokesMessage),
              const SectionLabel('Ink', rule: false),
              CellBar(
                values: const [PdfInk.black, PdfInk.blue],
                label: (ink) => ink == PdfInk.black ? 'Black' : 'Blue',
                chosen: _ink,
                onChosen: (ink) => setState(() => _ink = ink),
              ),
              const Hint(visibleOnlyMessage),
            ],
          ),
        ),
      ],
    );
  }

  Widget _placing(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final quiet = text.titleSmall?.copyWith(color: palette.onField);
    return DeskScreen(
      title: 'Place your signature',
      actions: [
        LinkButton(
          'Redraw',
          onPressed: () => setState(() => _phase = const _Drawing()),
        ),
      ],
      jacket: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Space.xl),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: tapTarget),
              child: Row(
                children: [
                  ExcludeSemantics(child: Text('Size', style: quiet)),
                  Expanded(
                    child: Semantics(
                      label: 'Size of the signature',
                      child: Slider(
                        value: _size.clamp(leastSize, mostSize),
                        min: leastSize,
                        max: mostSize,
                        onChanged: (size) => setState(() {
                          _size = size;
                          if (_pageSize case final page?) _clamp(page);
                        }),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          JacketBar(
            JacketAction('Sign', _run),
            ground: palette.field,
          ),
        ],
      ),
      child: DocumentPages(
        store: _store!,
        header: Padding(
          padding:
              const EdgeInsets.fromLTRB(Space.xl, Space.sm, Space.xl, Space.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Tap where it goes, or drag it there', style: quiet),
              if (_signedAlready)
                Text(alreadySignedMessage, style: text.bodySmall),
            ],
          ),
        ),
        builder: (context, page, size, picture) =>
            _pageToSign(page + 1, size, picture),
      ),
    );
  }

  Widget _pageToSign(int page, Size size, Widget picture) {
    final here = page == _page;
    if (here) {
      _pageSize = size;
      _clamp(size);
    }
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapUp: (details) => _place(page, details.localPosition, size),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(
            child: Semantics(
              image: true,
              button: !here,
              label: here
                  ? 'Page $page, with your signature'
                  : 'Page $page. Tap to put your signature here.',
              onTap: here
                  ? null
                  : () => _place(
                        page,
                        Offset(size.width * 0.72, size.height * 0.85),
                        size,
                      ),
              child: picture,
            ),
          ),
          if (here)
            Positioned.fromRect(
              rect: SignaturePlace(_left, _top, _size, _heightFor(size))
                  .toRect(size)
                  .inflate(_PlacedSignature.reach),
              child: _PlacedSignature(
                signature: _drawn,
                color: _inkColor(_ink),
                onMove: (delta) => setState(() {
                  _left += delta.dx / size.width;
                  _top += delta.dy / size.height;
                  _clamp(size);
                }),
                onResize: (dx, {required right, required bottom}) => setState(
                  () => _resize(size, dx, right: right, bottom: bottom),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// The signature in its frame, with round handles at the corners. A finger
/// that lands near a corner resizes it, anywhere else moves it.
class _PlacedSignature extends StatefulWidget {
  const _PlacedSignature({
    required this.signature,
    required this.color,
    required this.onMove,
    required this.onResize,
  });

  /// How far outside the frame a finger still gets it.
  static const reach = 20.0;

  final DrawnSignature signature;
  final Color color;
  final ValueChanged<Offset> onMove;
  final void Function(double dx, {required bool right, required bool bottom})
      onResize;

  @override
  State<_PlacedSignature> createState() => _PlacedSignatureState();
}

class _PlacedSignatureState extends State<_PlacedSignature> {
  /// The corner being dragged: whether it is at the right and the bottom.
  (bool, bool)? _corner;

  void _down(Offset at, Size size) {
    final frame = (Offset.zero & size).deflate(_PlacedSignature.reach);
    final right = at.dx > frame.center.dx;
    final bottom = at.dy > frame.center.dy;
    final corner = Offset(
      right ? frame.right : frame.left,
      bottom ? frame.bottom : frame.top,
    );
    // The middle of a small one must still move it.
    final near = math.min(28.0, frame.width / 4 + 10);
    _corner = (at - corner).distance <= near &&
            (at.dx - frame.center.dx).abs() > frame.width / 4
        ? (right, bottom)
        : null;
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, box) => Semantics(
          label: 'Your signature. Drag to move it.',
          child: ClaimedPointer(
            key: signatureBoxKey,
            onDown: (at) => _down(at, box.biggest),
            onMove: (delta, _) => switch (_corner) {
              (final right, final bottom) =>
                widget.onResize(delta.dx, right: right, bottom: bottom),
              null => widget.onMove(delta),
            },
            child: Stack(
              children: [
                Positioned.fill(
                  child: Padding(
                    padding: const EdgeInsets.all(_PlacedSignature.reach),
                    child: DecoratedBox(
                      decoration: const BoxDecoration(
                        border: Border.fromBorderSide(
                          BorderSide(color: Cloth.ink, width: 2),
                        ),
                      ),
                      child: CustomPaint(
                        painter: _SignaturePainter(
                          widget.signature,
                          widget.color,
                          fit: true,
                        ),
                      ),
                    ),
                  ),
                ),
                for (final x in const [-1.0, 1.0])
                  for (final y in const [-1.0, 1.0])
                    Positioned.fill(
                      child: Padding(
                        padding:
                            const EdgeInsets.all(_PlacedSignature.reach - 6),
                        child: Align(
                          alignment: Alignment(x, y),
                          child: Container(
                            width: 12,
                            height: 12,
                            decoration: const BoxDecoration(
                              color: Cloth.paper,
                              shape: BoxShape.circle,
                              border: Border.fromBorderSide(
                                BorderSide(color: Cloth.ink, width: 2),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
              ],
            ),
          ),
        ),
      );
}

Color _inkColor(PdfInk ink) => switch (ink) {
      PdfInk.black => const Color(0xFF000000),
      PdfInk.blue => const Color(0xFF0D268C),
    };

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
    return Semantics(
      label: 'Signature pad. Draw your signature here.',
      child: ColoredBox(
        // Like paper day and night: the ink is dark.
        color: Cloth.pad,
        child: ClipRect(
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
            child: Stack(
              fit: StackFit.expand,
              children: [
                const Positioned(
                  left: Space.xl,
                  right: Space.xl,
                  bottom: 55,
                  child: SizedBox(
                    height: 1.5,
                    child: ColoredBox(color: Cloth.inkQuiet),
                  ),
                ),
                CustomPaint(
                  painter: _SignaturePainter(DrawnSignature(strokes), color),
                ),
              ],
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
