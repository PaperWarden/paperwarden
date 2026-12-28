import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../platform_support.dart';
import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../documents/viewer_backend.dart';
import '../documents/find_backend.dart';
import '../library/library.dart';
import '../src/rust/api/document.dart';
import '../src/rust/api/find.dart';
import '../src/rust/api/probe.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/document_notices.dart';

/// The core the viewer uses. Tests override it.
final viewerBackendProvider = Provider<ViewerBackend>(
  (ref) => CoreViewerBackend(),
);

/// The picker the Files tab uses. Tests override it.
final documentPickerProvider = Provider<DocumentPicker>(
  (ref) => DocumentPicker(),
);

/// The most pixels the core renders a page to (`MAX_RENDER_PIXELS`).
const maxRenderPixels = 4096 * 4096;

/// How far a page can be enlarged, and how far a double tap goes.
const maxZoom = 5.0;
const doubleTapZoom = 2.5;

/// What one press of a zoom button changes.
const zoomStep = 1.5;

/// The most pixels in the sharper picture of an enlarged page: 32 MB each,
/// and only pages on the screen have one.
const maxSharpPixels = 8 * 1024 * 1024;

/// Picks a PDF, shows it, and removes the private copy when the viewer
/// closes.
Future<void> openPickedPdf(BuildContext context, WidgetRef ref) async {
  final result = await ref.read(documentPickerProvider).pick();
  if (!context.mounted) {
    if (result is PickedPdf) result.release();
    return;
  }
  switch (result) {
    case PickedPdf():
      ref
          .read(libraryProvider.notifier)
          .rememberLast(result.name ?? 'Document', LibrarySource.opened)
          .ignore();
      try {
        await Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => ViewerScreen(path: result.path, name: result.name),
          ),
        );
      } finally {
        result.release();
      }
    case PickCancelled():
      break;
    case PickFailed(:final reason):
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(pickFailureMessage(reason))),
      );
  }
}

/// Shows a PDF (#90): checks it first, then shows the refusal, or the pages
/// with what the user must be told above the first.
///
/// The pages form one continuous scroll. They render one at a time in the
/// isolated service, nearest first: those on screen, then a few ahead and
/// one behind. Pages near the reader keep their pixels; far ones release
/// them, and a render that falls far behind the reader is stopped
/// ([PageStore]).
///
/// Pinching, a double tap or the buttons enlarge the pages, which then move
/// sideways too. The pages on screen are drawn again, sharper, once the
/// enlarging stops.
///
/// Find looks for words on every page, in the isolated service too, and marks
/// them on the pages.
class ViewerScreen extends ConsumerStatefulWidget {
  const ViewerScreen({super.key, required this.path, this.name});

  /// The private copy to show; never the original.
  final String path;

  /// The file's name, for the title only.
  final String? name;

  @override
  ConsumerState<ViewerScreen> createState() => _ViewerScreenState();
}

sealed class _Phase {
  const _Phase();
}

final class _Opening extends _Phase {
  _Opening(this.cancel);
  final ViewerCancel cancel;
}

final class _Refused extends _Phase {
  const _Refused(this.reason);
  final RefusalReason reason;
}

final class _Stopped extends _Phase {
  const _Stopped();
}

final class _Failed extends _Phase {
  const _Failed(this.kind);
  final BridgeErrorKind kind;
}

final class _Open extends _Phase {
  _Open(this.notices, this.store);
  final List<DocumentNotice> notices;

  /// The rendered pages; it starts with page 1, rendered while opening.
  final PageStore store;
}

class _ViewerScreenState extends ConsumerState<ViewerScreen>
    with SingleTickerProviderStateMixin {
  _Phase? _phase;
  final _scroll = ScrollController();

  /// Sideways, when the pages are wider than the screen.
  final _side = ScrollController();
  final _header = GlobalKey();
  var _current = 0;

  /// Whether the find bar is open.
  var _finding = false;
  final _words = TextEditingController();
  ViewerCancel? _search;
  PdfFindings? _found;
  BridgeErrorKind? _findFailed;

  /// The match the reader is at.
  var _match = 0;

  /// The area the pages show in, and page 1's width over its height, once
  /// laid out.
  Size? _view;
  var _aspectRatio = 1.0;

  /// How much the pages are enlarged: 1 fits their width to the screen.
  var _zoom = 1.0;

  /// The fingers on the pages, by pointer, where they are now.
  final _fingers = <int, Offset>{};

  /// The pinch in progress: how far apart the fingers were and the zoom when
  /// it began, and the point between them now.
  ({double span, double zoom, Offset at})? _pinch;

  late final AnimationController _zooming = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
  );
  VoidCallback? _zoomTick;
  double? _zoomTarget;

  /// A page's width at [zoom].
  double _widthAt(double zoom) =>
      math.max(1, _view!.width - 2 * Space.lg) * zoom;

  /// A page's height in the list at [zoom], with the gap below it.
  double _extentAt(double zoom) => _widthAt(zoom) / _aspectRatio + Space.md;

  double? get _extent => _view == null ? null : _extentAt(_zoom);

  ViewerBackend get _backend => ref.read(viewerBackendProvider);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_phase == null) _open(renderBox(context));
  }

  Future<void> _open((int, int) box) async {
    final cancel = ViewerCancel();
    // Called while building for the first time: no setState needed.
    _phase = _Opening(cancel);
    _Phase next;
    try {
      final check = await _backend.check(widget.path, cancel);
      final refusal = check.refusal;
      if (refusal != null) {
        next = _Refused(refusal);
      } else {
        final first = await _backend.render(
          widget.path,
          page: 0,
          maxWidth: box.$1,
          maxHeight: box.$2,
          cancel: cancel,
        );
        next = _Open(
          check.notices,
          PageStore(
            backend: _backend,
            path: widget.path,
            box: box,
            pageCount: first.pageCount,
            first: first,
          ),
        );
      }
    } on BridgeError catch (error) {
      next = error.kind == BridgeErrorKind.cancelled
          ? const _Stopped()
          : _Failed(error.kind);
    }
    if (!mounted) {
      if (next is _Open) next.store.dispose();
      return;
    }
    setState(() => _phase = next);
    // Once laid out, render what fits on the screen.
    if (next case final _Open open) {
      open.store.focus(0);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _phase == open) _onScroll(open.store);
      });
    }
  }

  Future<void> _find() async {
    final words = _words.text.trim();
    _search?.cancel();
    if (words.isEmpty) return;
    final cancel = ViewerCancel();
    setState(() {
      _search = cancel;
      _found = null;
      _findFailed = null;
      _match = 0;
    });
    PdfFindings? found;
    BridgeErrorKind? failed;
    try {
      found = await ref
          .read(findBackendProvider)
          .find(widget.path, cancel, words: words);
    } on BridgeError catch (error) {
      if (error.kind != BridgeErrorKind.cancelled) failed = error.kind;
    }
    if (!mounted || !identical(_search, cancel)) return;
    // Start from the page being read.
    final here = found?.finds.indexWhere((find) => find.page > _current) ?? -1;
    setState(() {
      _search = null;
      _found = found;
      _findFailed = failed;
      _match = math.max(here, 0);
    });
    _showMatch();
  }

  void _closeFind() {
    _search?.cancel();
    _words.clear();
    setState(() {
      _finding = false;
      _search = null;
      _found = null;
      _findFailed = null;
    });
  }

  /// Moves [by] matches, round to the other end after the last.
  void _step(int by) {
    final count = _found?.finds.length ?? 0;
    if (count == 0) return;
    setState(() => _match = (_match + by) % count);
    _showMatch();
  }

  /// Scrolls the current match to the upper part of the screen.
  void _showMatch() {
    final finds = _found?.finds;
    final extent = _extent;
    if (finds == null || finds.isEmpty || extent == null) return;
    if (!_scroll.hasClients) return;
    final find = finds[_match];
    final top = boxesOf(find).firstOrNull?.top ?? 0;
    final position = _scroll.position;
    final target = _headerHeight +
        (find.page - 1) * extent +
        top * (extent - Space.md) -
        position.viewportDimension / 4;
    _scroll.animateTo(
      target.clamp(0, position.maxScrollExtent),
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeOut,
    );
    if (_zoom == 1 || !_side.hasClients) return;
    final middle = boxesOf(find).firstOrNull?.center.dx ?? 0.5;
    final side = _side.position;
    _side.animateTo(
      (Space.lg + middle * _widthAt(_zoom) - side.viewportDimension / 2)
          .clamp(0, side.maxScrollExtent),
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeOut,
    );
  }

  /// Enlarges the pages to [zoom], so that what was at [from] on the screen
  /// comes to [to].
  void _zoomTo(double zoom, {required Offset from, required Offset to}) {
    final view = _view;
    final phase = _phase;
    if (view == null || phase is! _Open) return;
    if (!_scroll.hasClients || !_side.hasClients) return;
    final next = zoom.clamp(1.0, maxZoom);
    final ratio = next / _zoom;
    final header = _headerHeight;
    final position = _scroll.position;
    final side = _side.position;

    // Pages grow, but the notices above them and the gaps between do not.
    var y = position.pixels + from.dy - header;
    if (y > 0) {
      final extent = _extentAt(_zoom);
      final page = (y / extent).floor();
      final inPage = y - page * extent;
      final height = extent - Space.md;
      y = page * _extentAt(next) +
          (inPage <= height
              ? inPage * ratio
              : height * ratio + inPage - height);
    }
    final x = Space.lg + (side.pixels + from.dx - Space.lg) * ratio;
    final bottom = header + phase.store.pageCount * _extentAt(next);
    final right = _widthAt(next) + 2 * Space.lg;

    setState(() => _zoom = next);
    for (final (scroll, offset, end) in [
      (position, y + header - to.dy, bottom - view.height),
      (side, x - to.dx, right - view.width),
    ]) {
      // A jump also ends the scroll the fingers started, which must not move
      // the pages too. The new offset can be past the end until the new sizes
      // are laid out, in this frame; going idle keeps it from springing back.
      scroll.jumpTo(offset.clamp(0.0, math.max(0.0, end)));
      if (scroll is ScrollPositionWithSingleContext) scroll.goIdle();
    }
  }

  /// Draws what is on screen now that the pages are at rest: once laid out.
  void _zoomSettled() {
    final phase = _phase;
    if (phase is! _Open) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _phase == phase) _onScroll(phase.store);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _stopZooming() {
    if (_zoomTick case final tick?) _zooming.removeListener(tick);
    _zoomTick = null;
    _zoomTarget = null;
    _zooming.stop();
  }

  /// Moves smoothly to [zoom], keeping [at] in place.
  Future<void> _animateZoom(double zoom, Offset at) async {
    _stopZooming();
    final begin = _zoom;
    final target = zoom.clamp(1.0, maxZoom);
    if (MediaQuery.disableAnimationsOf(context)) {
      _zoomTo(target, from: at, to: at);
      _zoomSettled();
      return;
    }
    void tick() {
      final t = Curves.easeOut.transform(_zooming.value);
      _zoomTo(ui.lerpDouble(begin, target, t)!, from: at, to: at);
    }

    _zoomTarget = target;
    _zoomTick = tick;
    _zooming.value = 0;
    _zooming.addListener(tick);
    await _zooming.forward().orCancel.catchError((_) {});
    if (!mounted || _zoomTick != tick) return;
    _stopZooming();
    _zoomSettled();
  }

  /// A zoom button: about the middle of the screen. Pressed again while the
  /// pages still move, it goes on from where they were going.
  void _zoomBy(double factor) {
    final view = _view;
    if (view == null) return;
    var target = (_zoomTarget ?? _zoom) * factor;
    if (target < 1.05) target = 1;
    _animateZoom(target, view.center(Offset.zero));
  }

  void _doubleTapped(Offset global) {
    final box = _pagesArea.currentContext?.findRenderObject();
    if (box is! RenderBox) return;
    _animateZoom(_zoom > 1.05 ? 1 : doubleTapZoom, box.globalToLocal(global));
  }

  final _pagesArea = GlobalKey();

  void _fingerDown(PointerDownEvent event) {
    if (event.kind == PointerDeviceKind.mouse) return;
    _fingers[event.pointer] = event.localPosition;
    if (_pinch != null) {
      // A third finger ends the pinch.
      _pinch = null;
      _zoomSettled();
    }
    if (_fingers.length != 2) return;
    _stopZooming();
    final (span, at) = _spread;
    _pinch = (span: span, zoom: _zoom, at: at);
  }

  /// How far apart the two fingers are, and the point between them.
  (double, Offset) get _spread {
    final [a, b] = _fingers.values.toList();
    return (math.max(1, (a - b).distance), (a + b) / 2);
  }

  void _fingerMoved(PointerMoveEvent event) {
    if (!_fingers.containsKey(event.pointer)) return;
    _fingers[event.pointer] = event.localPosition;
    final pinch = _pinch;
    if (pinch == null) return;
    final (span, at) = _spread;
    _pinch = (span: pinch.span, zoom: pinch.zoom, at: at);
    _zoomTo(pinch.zoom * span / pinch.span, from: pinch.at, to: at);
  }

  void _fingerUp(PointerEvent event) {
    if (_fingers.remove(event.pointer) == null) return;
    if (_pinch == null) return;
    _pinch = null;
    _zoomSettled();
  }

  @override
  void dispose() {
    _stopZooming();
    _zooming.dispose();
    _side.dispose();
    _search?.cancel();
    _words.dispose();
    switch (_phase) {
      case _Opening(:final cancel):
        cancel.cancel();
      case _Open(:final store):
        store.dispose();
      default:
        break;
    }
    _scroll.dispose();
    super.dispose();
  }

  double get _headerHeight {
    final box = _header.currentContext?.findRenderObject();
    return box is RenderBox && box.hasSize ? box.size.height : 0;
  }

  /// The page whose top is nearest the top of the screen, at [pixels].
  int _topPage(double pixels, double extent, int count) =>
      ((pixels - _headerHeight) / extent).round().clamp(0, count - 1);

  /// The page at [y] on the screen, when pages are enlarged and one can fill
  /// it.
  int _pageAt(double y, double extent, int count) =>
      ((_scroll.position.pixels + y - _headerHeight) / extent)
          .floor()
          .clamp(0, count - 1);

  /// Scrolled as far as the list goes, so no later page can come to the top.
  bool get _atEnd {
    final position = _scroll.position;
    return position.pixels >= position.maxScrollExtent - 0.5;
  }

  /// The page nearest the top of the screen is the current one; at the end
  /// of the list, the last page is, since it can't scroll any higher.
  void _onScroll(PageStore store) {
    final extent = _extent;
    if (extent == null || !_scroll.hasClients) return;
    final position = _scroll.position;
    final count = store.pageCount;
    final enlarged = _zoom > 1;
    final page = enlarged
        ? _pageAt(position.viewportDimension / 2, extent, count)
        : _atEnd && position.maxScrollExtent > 0
            ? count - 1
            : _topPage(position.pixels, extent, count);
    final first = enlarged
        ? _pageAt(0, extent, count)
        : _topPage(position.pixels, extent, count);
    final bottom = position.pixels - _headerHeight + position.viewportDimension;
    final last = (bottom / extent).floor().clamp(first, count - 1);
    if (page != _current) setState(() => _current = page);
    final moving = _pinch != null || _zoomTick != null;
    store.focus(
      first,
      lastVisible: last,
      // While the size still changes, what is there is stretched.
      sharp: moving ? store.sharpBox : sharpBoxFor(store, _zoom),
    );
  }

  void _goTo(int page) {
    final extent = _extent;
    if (extent == null || !_scroll.hasClients) return;
    final max = _scroll.position.maxScrollExtent;
    var target = page;
    // At the end the counter shows the last page, though earlier ones may
    // still be at the top; going back must leave the end, or nothing moves.
    if (_zoom == 1 && page < _current && _atEnd) {
      final count = (_phase as _Open).store.pageCount;
      target = math.min(page, _topPage(max, extent, count));
      if (_headerHeight + target * extent >= max - 0.5) target -= 1;
      target = math.max(target, 0);
    }
    _scroll.animateTo(
      (_headerHeight + target * extent).clamp(0, max),
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeOut,
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final phase = _phase;
    return PopScope(
      canPop: !_finding,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _closeFind();
      },
      child: Scaffold(
        backgroundColor: palette.background,
        appBar: _finding
            ? AppBar(
                leading: IconButton(
                  tooltip: 'Close find',
                  icon: const Icon(Icons.close),
                  onPressed: _closeFind,
                ),
                title: TextField(
                  controller: _words,
                  autofocus: true,
                  textInputAction: TextInputAction.search,
                  // Words from a private document must not be learned by the
                  // keyboard.
                  autocorrect: false,
                  enableSuggestions: false,
                  enableIMEPersonalizedLearning: false,
                  inputFormatters: [
                    LengthLimitingTextInputFormatter(maxFindCharacters),
                  ],
                  onSubmitted: (_) => _find(),
                  decoration: const InputDecoration(
                    hintText: 'Find in this PDF',
                    border: InputBorder.none,
                  ),
                ),
                actions: [
                  IconButton(
                    tooltip: 'Find',
                    icon: const Icon(Icons.search),
                    onPressed: () {
                      FocusScope.of(context).unfocus();
                      _find();
                    },
                  ),
                ],
              )
            : AppBar(
                title: Text(
                  widget.name ?? 'Document',
                  overflow: TextOverflow.ellipsis,
                ),
                actions: [
                  if (phase is _Open && hasEngineService)
                    IconButton(
                      tooltip: 'Find in this PDF',
                      icon: const Icon(Icons.search),
                      onPressed: () => setState(() => _finding = true),
                    ),
                ],
              ),
        body: SafeArea(
          child: switch (phase) {
            null || _Opening() => _Message(
                busy: true,
                title: openingLabel,
                action: phase is _Opening
                    ? _CancelButton(onPressed: phase.cancel.cancel)
                    : null,
              ),
            _Refused(:final reason) =>
              _Centered(child: DocumentRefusal(reason)),
            _Stopped() => const _Message(
                icon: Icons.stop_circle_outlined,
                title: cancelledTitle,
                body: cancelledBody,
              ),
            _Failed(:final kind) => _Message(
                icon: Icons.error_outline,
                title: failedTitle,
                body: failureReason(kind),
              ),
            _Open() => _pagesView(phase),
          },
        ),
      ),
    );
  }

  /// What the find bar says: how the search went, and which match is shown.
  String get _findStatus {
    final failed = _findFailed;
    final found = _found;
    if (failed != null) {
      return failed == BridgeErrorKind.timedOut
          ? 'This took too long and was stopped.'
          : 'Something went wrong while searching.';
    }
    if (_search != null) return 'Searching…';
    if (found == null) return 'Type what to find';
    final count = found.finds.length;
    if (count > 0) {
      return '${_match + 1} of $count${found.more ? '+' : ''}';
    }
    return found.pagesWithoutText == found.pageCount
        ? 'This PDF has no text to search, as in a scan'
        : 'Not found';
  }

  Widget _findBar() {
    final palette = context.palette;
    final many = (_found?.finds.length ?? 0) > 1;
    return Row(
      children: [
        IconButton(
          tooltip: 'Previous match',
          icon: const Icon(Icons.keyboard_arrow_up),
          onPressed: many ? () => _step(-1) : null,
        ),
        Expanded(
          child: Semantics(
            liveRegion: true,
            child: Text(
              _findStatus,
              textAlign: TextAlign.center,
              style: Theme.of(context)
                  .textTheme
                  .labelLarge
                  ?.copyWith(color: palette.text),
            ),
          ),
        ),
        IconButton(
          tooltip: 'Next match',
          icon: const Icon(Icons.keyboard_arrow_down),
          onPressed: many ? () => _step(1) : null,
        ),
      ],
    );
  }

  Widget _pagesView(_Open open) {
    final palette = context.palette;
    final store = open.store;
    final count = store.pageCount;
    return Column(
      children: [
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              _view = constraints.biggest;
              _aspectRatio = store.aspectRatio;
              final extent = _extentAt(_zoom);
              final pages = NotificationListener<ScrollNotification>(
                onNotification: (_) {
                  _onScroll(store);
                  return false;
                },
                child: CustomScrollView(
                  controller: _scroll,
                  slivers: [
                    SliverToBoxAdapter(
                      child: Align(
                        alignment: Alignment.topLeft,
                        // The notices keep to the screen's width.
                        child: SizedBox(
                          key: _header,
                          width: constraints.maxWidth,
                          child: Padding(
                            padding: const EdgeInsets.all(Space.lg),
                            child: open.notices.isEmpty
                                ? const SizedBox.shrink()
                                : DocumentNotices(open.notices),
                          ),
                        ),
                      ),
                    ),
                    SliverFixedExtentList(
                      itemExtent: extent,
                      delegate: SliverChildBuilderDelegate(
                        (context, index) => Padding(
                          padding: const EdgeInsets.fromLTRB(
                              Space.lg, 0, Space.lg, Space.md),
                          child: _PageTile(
                            key: ValueKey(index),
                            store: store,
                            page: index,
                            onDoubleTap: _doubleTapped,
                            marks: [
                              for (final (at, find)
                                  in (_found?.finds ?? const <PdfFind>[])
                                      .indexed)
                                if (find.page == index + 1)
                                  (boxes: boxesOf(find), current: at == _match),
                            ],
                          ),
                        ),
                        childCount: count,
                      ),
                    ),
                  ],
                ),
              );
              return Listener(
                key: _pagesArea,
                onPointerDown: _fingerDown,
                onPointerMove: _fingerMoved,
                onPointerUp: _fingerUp,
                onPointerCancel: _fingerUp,
                child: SingleChildScrollView(
                  controller: _side,
                  scrollDirection: Axis.horizontal,
                  physics:
                      _zoom == 1 ? const NeverScrollableScrollPhysics() : null,
                  child: SizedBox(
                    width: _widthAt(_zoom) + 2 * Space.lg,
                    height: constraints.maxHeight,
                    child: pages,
                  ),
                ),
              );
            },
          ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: palette.surface,
            border: Border(top: BorderSide(color: palette.outline)),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: Space.sm),
            child: _finding
                ? _findBar()
                : Row(
                    children: [
                      IconButton(
                        tooltip: 'Zoom out',
                        icon: const Icon(Icons.zoom_out),
                        onPressed:
                            _zoom > 1 ? () => _zoomBy(1 / zoomStep) : null,
                      ),
                      IconButton(
                        tooltip: 'Previous page',
                        icon: const Icon(Icons.chevron_left),
                        onPressed:
                            _current > 0 ? () => _goTo(_current - 1) : null,
                      ),
                      Expanded(
                        child: Semantics(
                          liveRegion: true,
                          child: Text(
                            pageLabel(_current + 1, count),
                            textAlign: TextAlign.center,
                            style: Theme.of(context)
                                .textTheme
                                .labelLarge
                                ?.copyWith(color: palette.text),
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Next page',
                        icon: const Icon(Icons.chevron_right),
                        onPressed: _current < count - 1
                            ? () => _goTo(_current + 1)
                            : null,
                      ),
                      IconButton(
                        tooltip: 'Zoom in',
                        icon: const Icon(Icons.zoom_in),
                        onPressed:
                            _zoom < maxZoom ? () => _zoomBy(zoomStep) : null,
                      ),
                    ],
                  ),
          ),
        ),
      ],
    );
  }
}

/// The render box for a page shown at the screen's width: physical pixels,
/// within the core's pixel cap.
(int, int) renderBox(BuildContext context) {
  final media = MediaQuery.of(context);
  final width = ((media.size.width - 2 * Space.lg) * media.devicePixelRatio)
      .floor()
      .clamp(1, 4096);
  final height = math.min(4096, maxRenderPixels ~/ width);
  return (width, height);
}

/// The render box for a sharper picture of pages shown at [zoom], within the
/// core's size cap and [maxSharpPixels]; null when the usual picture is sharp
/// enough.
(int, int)? sharpBoxFor(PageStore store, double zoom) {
  final width = math
      .min(
        store.box.$1 * zoom,
        math.sqrt(maxSharpPixels * store.aspectRatio),
      )
      .floor()
      .clamp(1, 4096);
  if (width < store.box.$1 * 1.2) return null;
  return (width, math.min(4096, maxSharpPixels ~/ width));
}

/// The pages of an open document, rendered for the scroll view.
///
/// Each render runs in a fresh isolated process, so it takes a moment.
/// Pages are rendered one at a time, nearest first: the page being read,
/// then the next few, then the one before. Pages near the one being read
/// keep their pixels, so scrolling back shows them at once; pages further
/// away release them. A render that falls far behind the reader is stopped
/// and asked for again when it is needed.
///
/// When the pages are enlarged, those on screen get a second, sharper picture
/// ([sharpBox]). It is released as soon as its page leaves the screen.
class PageStore extends ChangeNotifier {
  PageStore({
    required this.backend,
    required this.path,
    required this.box,
    required this.pageCount,
    required PageImage first,
  }) : aspectRatio = first.image.width / first.image.height {
    _images[0] = first;
  }

  final ViewerBackend backend;
  final String path;

  /// The render box, in physical pixels.
  final (int, int) box;
  final int pageCount;

  /// Page 1's width over its height; every page is laid out at it.
  final double aspectRatio;

  /// How many pages ahead of and behind the current one are rendered early.
  static const renderAhead = 3;
  static const renderBehind = 1;

  /// How many pages ahead of and behind the current one keep their pixels.
  static const keepAhead = 5;
  static const keepBehind = 3;

  final _images = <int, PageImage>{};
  final _failed = <int>{};
  final _stopped = <int>{};
  var _focus = 0;
  var _lastVisible = 0;
  int? _active;

  /// The box of the sharper picture being drawn; null for a usual one.
  (int, int)? _activeSharp;
  ViewerCancel? _activeCancel;

  /// The box for sharper pictures of the pages on screen, if they are wanted.
  (int, int)? get sharpBox => _sharpBox;
  (int, int)? _sharpBox;
  final _sharp = <int, ({(int, int) box, PageImage image})>{};

  /// Pages whose sharper picture failed: the usual one stays.
  final _sharpFailed = <int>{};
  var _userStopped = false;
  var _disposed = false;

  PageImage? image(int page) => _sharp[page]?.image ?? _images[page];
  bool isFailed(int page) => _failed.contains(page);
  bool isStopped(int page) => _stopped.contains(page);
  bool isRendering(int page) => _active == page && _activeSharp == null;

  /// The page being read, and the last page on screen, changed: render
  /// what is on screen and around it, release far pages. The pages on screen
  /// also get a picture that fits [sharp], if it is given.
  void focus(int page, {int? lastVisible, (int, int)? sharp}) {
    _focus = page;
    _lastVisible = math.max(page, lastVisible ?? page);
    if (sharp != _sharpBox) {
      _sharpBox = sharp;
      _sharpFailed.clear();
    }
    _release();
    _next();
  }

  bool _onScreen(int page) => page >= _focus && page <= _lastVisible;

  /// Stops drawing [page]; it stays blank until [retry].
  void stop(int page) {
    if (!isRendering(page)) return;
    _userStopped = true;
    _activeCancel?.cancel();
  }

  /// Draws [page] again after it failed or was stopped.
  void retry(int page) {
    _failed.remove(page);
    _stopped.remove(page);
    notifyListeners();
    _next();
  }

  bool _missing(int page) =>
      page >= 0 &&
      page < pageCount &&
      !_images.containsKey(page) &&
      !_failed.contains(page) &&
      !_stopped.contains(page);

  /// What to draw next: the pages on screen, then their sharper pictures,
  /// then the pages around them.
  ({int page, (int, int)? sharp})? get _wanted {
    for (var page = _focus; page <= _lastVisible; page++) {
      if (_missing(page)) return (page: page, sharp: null);
    }
    final sharp = _sharpBox;
    if (sharp != null) {
      for (var page = _focus; page <= _lastVisible; page++) {
        if (_images.containsKey(page) &&
            !_sharpFailed.contains(page) &&
            _sharp[page]?.box != sharp) {
          return (page: page, sharp: sharp);
        }
      }
    }
    for (final page in [
      for (var i = 1; i <= renderAhead; i++) _lastVisible + i,
      for (var i = 1; i <= renderBehind; i++) _focus - i,
    ]) {
      if (_missing(page)) return (page: page, sharp: null);
    }
    return null;
  }

  void _next() {
    if (_disposed) return;
    final active = _active;
    if (active != null) {
      final sharp = _activeSharp;
      final far = sharp != null
          ? !_onScreen(active) || sharp != _sharpBox
          : active < _focus - keepBehind || active > _lastVisible + keepAhead;
      if (far) {
        _userStopped = false;
        _activeCancel?.cancel();
      }
      return;
    }
    if (_wanted case final wanted?) _render(wanted.page, wanted.sharp);
  }

  Future<void> _render(int page, (int, int)? sharp) async {
    final cancel = ViewerCancel();
    _active = page;
    _activeSharp = sharp;
    _activeCancel = cancel;
    _userStopped = false;
    notifyListeners();
    try {
      final image = await backend.render(
        path,
        page: page,
        maxWidth: (sharp ?? box).$1,
        maxHeight: (sharp ?? box).$2,
        cancel: cancel,
      );
      if (_disposed) {
        image.dispose();
        return;
      }
      if (sharp == null) {
        _images[page] = image;
      } else {
        _sharp.remove(page)?.image.dispose();
        _sharp[page] = (box: sharp, image: image);
      }
    } on BridgeError catch (error) {
      if (_disposed) return;
      if (error.kind != BridgeErrorKind.cancelled) {
        (sharp == null ? _failed : _sharpFailed).add(page);
      } else if (_userStopped) {
        _stopped.add(page);
      }
    }
    _active = null;
    _activeSharp = null;
    _activeCancel = null;
    _release();
    notifyListeners();
    _next();
  }

  void _release() {
    final far = _images.keys
        .where((page) =>
            page < _focus - keepBehind || page > _lastVisible + keepAhead)
        .toList();
    for (final page in far) {
      _images.remove(page)?.dispose();
    }
    final blurred = [
      for (final page in _sharp.keys)
        if (_sharpBox == null || !_onScreen(page)) page,
    ];
    for (final page in blurred) {
      _sharp.remove(page)?.image.dispose();
    }
    if (blurred.isNotEmpty) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _activeCancel?.cancel();
    for (final image in _images.values) {
      image.dispose();
    }
    _images.clear();
    for (final sharp in _sharp.values) {
      sharp.image.dispose();
    }
    _sharp.clear();
    super.dispose();
  }
}

typedef _Mark = ({List<Rect> boxes, bool current});

/// Marks matches on a page shown with [BoxFit.contain].
class _MarkPainter extends CustomPainter {
  const _MarkPainter(this.marks, this.page, this.color);

  final List<_Mark> marks;
  final Size page;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final shown = Alignment.center.inscribe(
      applyBoxFit(BoxFit.contain, page, size).destination,
      Offset.zero & size,
    );
    for (final mark in marks) {
      for (final box in mark.boxes) {
        final area = Rect.fromLTWH(
          shown.left + box.left * shown.width,
          shown.top + box.top * shown.height,
          box.width * shown.width,
          box.height * shown.height,
        ).inflate(1);
        canvas.drawRect(area, Paint()..color = color.withValues(alpha: 0.25));
        if (mark.current) {
          canvas.drawRect(
            area.inflate(1),
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = 2
              ..color = color,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(_MarkPainter old) =>
      old.marks != marks || old.page != page || old.color != color;
}

/// One page in the list: its image, or what is happening to it. It holds
/// its own handle to the image, so the store can release a page at any
/// time without pulling pixels from under the screen.
class _PageTile extends StatefulWidget {
  const _PageTile({
    super.key,
    required this.store,
    required this.page,
    required this.onDoubleTap,
    this.marks = const [],
  });

  final PageStore store;
  final int page;

  /// Called with where on the screen the page was tapped twice.
  final ValueChanged<Offset> onDoubleTap;

  /// Matches on this page, in fractions of it.
  final List<_Mark> marks;

  @override
  State<_PageTile> createState() => _PageTileState();
}

class _PageTileState extends State<_PageTile> {
  PageImage? _source;
  ui.Image? _image;

  @override
  void initState() {
    super.initState();
    widget.store.addListener(_changed);
    _sync();
  }

  void _sync() {
    final source = widget.store.image(widget.page);
    if (identical(source, _source)) return;
    _image?.dispose();
    _source = source;
    _image = source?.image.clone();
  }

  void _changed() {
    if (mounted) setState(_sync);
  }

  @override
  void dispose() {
    widget.store.removeListener(_changed);
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final store = widget.store;
    final page = widget.page;
    final label = pageLabel(page + 1, store.pageCount);
    final image = _image;
    final source = _source;
    if (image != null && source != null) {
      return Semantics(
        container: true,
        image: true,
        label: label,
        value: source.text.isEmpty ? noPageText : source.text,
        child: ExcludeSemantics(
          child: GestureDetector(
            onDoubleTapDown: (details) =>
                widget.onDoubleTap(details.globalPosition),
            // Without it, the double tap is not recognized at all.
            onDoubleTap: () {},
            child: CustomPaint(
              foregroundPainter: widget.marks.isEmpty
                  ? null
                  : _MarkPainter(
                      widget.marks,
                      Size(image.width.toDouble(), image.height.toDouble()),
                      context.palette.accent,
                    ),
              child: RawImage(
                image: image,
                fit: BoxFit.contain,
                width: double.infinity,
                height: double.infinity,
              ),
            ),
          ),
        ),
      );
    }
    final failed = store.isFailed(page);
    if (failed || store.isStopped(page)) {
      return _Message(
        inPage: true,
        icon: failed ? Icons.error_outline : Icons.stop_circle_outlined,
        title: failed ? pageFailed : pageCancelled,
        body: label,
        action: OutlinedButton(
          style: OutlinedButton.styleFrom(
            foregroundColor: context.palette.text,
            side: BorderSide(color: context.palette.outline),
          ),
          onPressed: () => store.retry(page),
          child: Text(failed ? 'Try again' : 'Show page'),
        ),
      );
    }
    return _Message(
      inPage: true,
      busy: true,
      title: 'Drawing ${label.toLowerCase()}…',
      action: store.isRendering(page)
          ? _CancelButton(onPressed: () => store.stop(page))
          : null,
    );
  }
}

/// Stops what is in progress. In the text colour, which meets contrast in
/// both themes.
class _CancelButton extends StatelessWidget {
  const _CancelButton({required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => TextButton(
        style: TextButton.styleFrom(foregroundColor: context.palette.text),
        onPressed: onPressed,
        child: const Text('Cancel'),
      );
}

class _Centered extends StatelessWidget {
  const _Centered({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(Space.lg),
          child: child,
        ),
      );
}

/// A state with no page: busy, stopped or failed.
class _Message extends StatelessWidget {
  const _Message({
    required this.title,
    this.body,
    this.icon,
    this.busy = false,
    this.action,
    this.inPage = false,
  });

  final String title;
  final String? body;
  final IconData? icon;
  final bool busy;
  final Widget? action;

  /// Shown in place of a page in the list: on a page-coloured placeholder,
  /// near its top, so it is in view as soon as the page starts to be.
  final bool inPage;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (busy)
          const CircularProgressIndicator()
        else if (icon != null)
          ExcludeSemantics(
            child: Icon(icon, size: 40, color: palette.textSecondary),
          ),
        const SizedBox(height: Space.lg),
        Semantics(
          liveRegion: true,
          child: Text(
            title,
            textAlign: TextAlign.center,
            style: text.titleMedium?.copyWith(color: palette.text),
          ),
        ),
        if (body != null) ...[
          const SizedBox(height: Space.sm),
          Text(
            body!,
            textAlign: TextAlign.center,
            style: text.bodyMedium?.copyWith(color: palette.textSecondary),
          ),
        ],
        if (action != null) ...[
          const SizedBox(height: Space.lg),
          action!,
        ],
      ],
    );
    if (!inPage) return _Centered(child: content);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: palette.surface,
        border: Border.all(color: palette.outline),
      ),
      child: SingleChildScrollView(
        padding:
            const EdgeInsets.fromLTRB(Space.lg, Space.xxxl, Space.lg, Space.lg),
        child: Center(child: content),
      ),
    );
  }
}
