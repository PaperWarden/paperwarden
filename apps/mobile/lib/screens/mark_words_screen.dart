import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_copy.dart';
import '../documents/find_backend.dart' show boxesOf;
import '../documents/redaction_marks.dart';
import '../documents/viewer_backend.dart';
import '../src/rust/api/find.dart';
import '../src/rust/api/probe.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/claimed_pointer.dart';
import '../widgets/document_pages.dart';
import '../widgets/jacket.dart';
import '../widgets/paper.dart';
import '../widgets/screens.dart';
import '../widgets/tool_drawing.dart';
import '../widgets/tool_layouts.dart';
import 'find_to_redact_screen.dart';
import 'viewer_screen.dart';

/// A page being marked, for tests to draw on.
const redactPageKey = ValueKey('redact-page');

/// Words are dragged across, hardly ever along their height too, so a box is
/// at least as high as a line of print.
const _leastHeight = 16.0;

const tooManyBoxesMessage = "That's as many places as one copy can hold. "
    'Black these out, then do it again on the copy.';

const _howTo = 'Drag across words to hide them';
const _howToUndo = 'Tap a black box to take it away';

/// Pages to draw black boxes on: what they cover is removed later, by the
/// caller. [marks] are changed in place, so leaving loses nothing.
class MarkWordsScreen extends ConsumerStatefulWidget {
  const MarkWordsScreen({
    super.key,
    required this.path,
    required this.marks,
    required this.action,
  });

  /// The private copy.
  final String path;
  final RedactionMarks marks;

  /// What the jacket does, with so many places marked.
  final JacketAction Function(int places) action;

  @override
  ConsumerState<MarkWordsScreen> createState() => _MarkWordsScreenState();
}

class _MarkWordsScreenState extends ConsumerState<MarkWordsScreen> {
  final _opening = ViewerCancel();
  final _pages = DocumentPagesController();
  PageStore? _store;
  BridgeErrorKind? _failed;
  var _started = false;

  /// The box being drawn, on [_drawingOn], in fractions of the page.
  int? _drawingOn;
  Offset _from = Offset.zero;
  Offset _to = Offset.zero;

  /// Whether the box drawn last has its handles.
  var _handles = false;

  RedactionMarks get _marks => widget.marks;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    _open();
  }

  @override
  void dispose() {
    _opening.cancel();
    _store?.dispose();
    super.dispose();
  }

  Future<void> _open() async {
    try {
      final store = await PageStore.open(
        ref.read(viewerBackendProvider),
        widget.path,
        box: renderBox(context),
        cancel: _opening,
      );
      if (!mounted) return store.dispose();
      setState(() => _store = store);
    } on BridgeError catch (error) {
      if (mounted) setState(() => _failed = error.kind);
    }
  }

  Offset _fraction(Offset position, Size page) => Offset(
        (position.dx / page.width).clamp(0.0, 1.0),
        (position.dy / page.height).clamp(0.0, 1.0),
      );

  Rect _box(Size page) {
    final box = Rect.fromPoints(_from, _to);
    final least = _leastHeight / page.height;
    if (box.height >= least) return box;
    final top = (box.center.dy - least / 2).clamp(0.0, 1.0 - least);
    return Rect.fromLTRB(box.left, top, box.right, top + least);
  }

  void _start(int page, Offset position, Size size) => setState(() {
        _drawingOn = page;
        _from = _to = _fraction(position, size);
      });

  void _draw(Offset position, Size size) =>
      setState(() => _to = _fraction(position, size));

  void _finish(Size size) {
    final page = _drawingOn;
    if (page == null) return;
    final box = _box(size);
    setState(() => _drawingOn = null);
    if (box.width * size.width < 4) return;
    if (!_marks.add(page, box)) return say(context, tooManyBoxesMessage);
    setState(() => _handles = true);
  }

  void _tap(int page, Offset position, Size size) {
    final gone = _marks.removeAt(
      page,
      _fraction(position, size),
      slop: Offset(8 / size.width, 8 / size.height),
    );
    if (gone) setState(() => _handles = false);
  }

  void _resize({required bool left, required double by}) {
    final box = _marks.last?.$2;
    if (box == null) return;
    const least = 0.01;
    setState(() {
      _marks.resizeLast(
        left
            ? Rect.fromLTRB(
                math.min(box.left + by, box.right - least),
                box.top,
                box.right,
                box.bottom,
              )
            : Rect.fromLTRB(
                box.left,
                box.top,
                math.max(box.right + by, box.left + least),
                box.bottom,
              ),
      );
    });
  }

  void _undo() => setState(() {
        _marks.undo();
        _handles = false;
      });

  /// Searches the text and marks what the user chooses. The boxes can be
  /// taken away or added to like any other.
  Future<void> _find() async {
    final finds = await Navigator.of(context).push(
      MaterialPageRoute<List<PdfFind>>(
        builder: (_) => FindToRedactScreen(path: widget.path),
      ),
    );
    if (!mounted || finds == null || finds.isEmpty) return;
    final fitted = _marks.addAll([
      for (final find in finds)
        for (final box in boxesOf(find)) (find.page, box),
    ]);
    setState(() => _handles = false);
    if (!fitted) say(context, tooManyBoxesMessage);
    _pages.show(finds.first.page - 1);
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final failed = _failed;
    if (failed != null) {
      return ToolStart(
        title: "Couldn't open this PDF",
        message: redactFailureReason(failed),
        drawing: ToolDrawing.blackOut,
        failed: true,
        action: JacketAction('Back', () => Navigator.of(context).pop()),
      );
    }
    final store = _store;
    final places = _marks.count;
    return DeskScreen(
      title: 'Black out words',
      actions: [
        IconButton(
          tooltip: 'Undo',
          icon: const Icon(Icons.undo),
          onPressed: places == 0 ? null : _undo,
        ),
      ],
      jacket: JacketBar(
        store == null
            ? JacketAction(widget.action(places).label, null)
            : widget.action(places),
        ground: palette.field,
      ),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Space.xl,
              0,
              Space.xl,
              Space.sm,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      store == null
                          ? openingLabel
                          : places == 0
                              ? _howTo
                              : _howToUndo,
                      style: Theme.of(context)
                          .textTheme
                          .titleSmall
                          ?.copyWith(color: palette.onField),
                    ),
                  ),
                ),
                const SizedBox(width: Space.lg),
                LinkButton(
                  'Find for me',
                  onPressed: store == null ? null : _find,
                ),
              ],
            ),
          ),
          Expanded(
            child: store == null
                ? const SizedBox.shrink()
                : DocumentPages(
                    store: store,
                    controller: _pages,
                    builder: (context, page, size, picture) =>
                        _page(page + 1, size, picture),
                  ),
          ),
        ],
      ),
    );
  }

  Widget _page(int page, Size size, Widget picture) {
    Rect onPage(Rect box) => Rect.fromLTRB(
          box.left * size.width,
          box.top * size.height,
          box.right * size.width,
          box.bottom * size.height,
        );
    final boxes = _marks.on(page);
    final last =
        _handles && _marks.last?.$1 == page ? onPage(_marks.last!.$2) : null;
    return GestureDetector(
      key: redactPageKey,
      behavior: HitTestBehavior.opaque,
      // From where the finger came down, not from where it was recognized.
      dragStartBehavior: DragStartBehavior.down,
      onTapUp: (details) => _tap(page, details.localPosition, size),
      // Across draws and along scrolls. Holding first draws either way.
      onHorizontalDragStart: (details) =>
          _start(page, details.localPosition, size),
      onHorizontalDragUpdate: (details) => _draw(details.localPosition, size),
      onHorizontalDragEnd: (_) => _finish(size),
      onHorizontalDragCancel: () => setState(() => _drawingOn = null),
      onLongPressStart: (details) => _start(page, details.localPosition, size),
      onLongPressMoveUpdate: (details) => _draw(details.localPosition, size),
      onLongPressEnd: (_) => _finish(size),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(
            child: Semantics(
              image: true,
              label: 'Page $page. Drag across words to hide them, or use '
                  'Find for me.',
              child: picture,
            ),
          ),
          for (final box in boxes)
            Positioned.fromRect(
              rect: onPage(box),
              child: Semantics(
                button: true,
                label: 'A black box. Tap to take it away.',
                onTap: () {
                  _marks.removeAt(page, box.center);
                  setState(() => _handles = false);
                },
                child: const ColoredBox(color: Color(0xFF000000)),
              ),
            ),
          if (_drawingOn == page)
            Positioned.fromRect(
              rect: onPage(_box(size)),
              child: const DecoratedBox(
                decoration: BoxDecoration(
                  color: Color(0x99000000),
                  border: Border.fromBorderSide(
                    BorderSide(color: Cloth.ink, width: 2),
                  ),
                ),
              ),
            ),
          if (last != null) ...[
            Positioned.fromRect(
              rect: last.inflate(4),
              child: const IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    border: Border.fromBorderSide(
                      BorderSide(color: Cloth.ink, width: 2),
                    ),
                  ),
                ),
              ),
            ),
            for (final left in [true, false])
              Positioned.fromRect(
                // Mostly beside the box, so the box itself can be tapped.
                rect: Rect.fromCenter(
                  center: Offset(
                    left ? last.left - 4 : last.right + 4,
                    last.center.dy,
                  ),
                  width: 32,
                  height: tapTarget,
                ),
                child: ExcludeSemantics(
                  child: ClaimedPointer(
                    onMove: (delta, _) =>
                        _resize(left: left, by: delta.dx / size.width),
                    child: Center(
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
              ),
          ],
        ],
      ),
    );
  }
}

/// Why the page could not be marked or the copy not made, in the user's
/// words.
String redactFailureReason(BridgeErrorKind kind) => switch (kind) {
      BridgeErrorKind.refused =>
        "This file isn't a PDF PaperWarden can open, is protected by a "
            'password, or is too large. If it has a password, remove it '
            'first with the Password tool.',
      BridgeErrorKind.unreadable => "PaperWarden couldn't read this file.",
      BridgeErrorKind.timedOut => 'This took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this phone for the copy.",
      _ => 'Something went wrong, and nothing was saved. Your file was not '
          'changed.',
    };
