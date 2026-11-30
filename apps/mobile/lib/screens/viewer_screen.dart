import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../documents/viewer_backend.dart';
import '../src/rust/api/document.dart';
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
/// Pages render one at a time in the isolated service, each only while it
/// is on screen; a page that leaves the screen stops rendering and releases
/// its pixels.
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
  _Open(this.notices, this.pageCount, this.firstPage);
  final List<DocumentNotice> notices;
  final int pageCount;

  /// Page 1, rendered while opening; the page view takes it.
  PageImage? firstPage;
}

class _ViewerScreenState extends ConsumerState<ViewerScreen> {
  _Phase? _phase;
  final _pages = PageController();
  var _current = 0;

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
        next = _Open(check.notices, first.pageCount, first);
      }
    } on BridgeError catch (error) {
      next = error.kind == BridgeErrorKind.cancelled
          ? const _Stopped()
          : _Failed(error.kind);
    }
    if (!mounted) {
      if (next is _Open) next.firstPage?.dispose();
      return;
    }
    setState(() => _phase = next);
  }

  @override
  void dispose() {
    switch (_phase) {
      case _Opening(:final cancel):
        cancel.cancel();
      case _Open(:final firstPage):
        firstPage?.dispose();
      default:
        break;
    }
    _pages.dispose();
    super.dispose();
  }

  void _goTo(int page) => _pages.animateToPage(
        page,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      );

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final phase = _phase;
    return Scaffold(
      backgroundColor: palette.background,
      appBar: AppBar(
        title: Text(widget.name ?? 'Document', overflow: TextOverflow.ellipsis),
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
          _Refused(:final reason) => _Centered(child: DocumentRefusal(reason)),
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
    );
  }

  Widget _pagesView(_Open open) {
    final palette = context.palette;
    final count = open.pageCount;
    return Column(
      children: [
        Expanded(
          child: PageView.builder(
            controller: _pages,
            itemCount: count,
            onPageChanged: (page) => setState(() => _current = page),
            itemBuilder: (context, index) => _PageView(
              key: ValueKey(index),
              path: widget.path,
              page: index,
              pageCount: count,
              notices: index == 0 ? open.notices : const [],
              initial: index == 0 ? _take(open) : null,
            ),
          ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            color: palette.surface,
            border: Border(top: BorderSide(color: palette.outline)),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: Space.sm),
            child: Row(
              children: [
                IconButton(
                  tooltip: 'Previous page',
                  icon: const Icon(Icons.chevron_left),
                  onPressed: _current > 0 ? () => _goTo(_current - 1) : null,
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
                  onPressed:
                      _current < count - 1 ? () => _goTo(_current + 1) : null,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  PageImage? _take(_Open open) {
    final page = open.firstPage;
    open.firstPage = null;
    return page;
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

sealed class _PageState {
  const _PageState();
}

final class _Rendering extends _PageState {
  _Rendering(this.cancel);
  final ViewerCancel cancel;
}

final class _Shown extends _PageState {
  const _Shown(this.image);
  final PageImage image;
}

final class _NotShown extends _PageState {
  const _NotShown({required this.failed});
  final bool failed;
}

/// One page. It renders when built and stops, releasing its pixels, when
/// it leaves the screen.
class _PageView extends ConsumerStatefulWidget {
  const _PageView({
    super.key,
    required this.path,
    required this.page,
    required this.pageCount,
    required this.notices,
    this.initial,
  });

  final String path;
  final int page;
  final int pageCount;
  final List<DocumentNotice> notices;
  final PageImage? initial;

  @override
  ConsumerState<_PageView> createState() => _PageViewState();
}

class _PageViewState extends ConsumerState<_PageView> {
  _PageState? _state;

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    if (initial != null) _state = _Shown(initial);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_state == null) _render(firstBuild: true);
  }

  Future<void> _render({bool firstBuild = false}) async {
    final cancel = ViewerCancel();
    final box = renderBox(context);
    _state = _Rendering(cancel);
    if (!firstBuild) setState(() {});
    _PageState next;
    try {
      next = _Shown(await ref.read(viewerBackendProvider).render(
            widget.path,
            page: widget.page,
            maxWidth: box.$1,
            maxHeight: box.$2,
            cancel: cancel,
          ));
    } on BridgeError catch (error) {
      next = _NotShown(failed: error.kind != BridgeErrorKind.cancelled);
    }
    if (!mounted) {
      if (next is _Shown) next.image.dispose();
      return;
    }
    setState(() => _state = next);
  }

  @override
  void dispose() {
    switch (_state) {
      case _Rendering(:final cancel):
        cancel.cancel();
      case _Shown(:final image):
        image.dispose();
      default:
        break;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final label = pageLabel(widget.page + 1, widget.pageCount);
    final page = switch (_state) {
      null || _Rendering() => _Message(
          busy: true,
          title: 'Drawing ${label.toLowerCase()}…',
          action: _state is _Rendering
              ? _CancelButton(onPressed: (_state! as _Rendering).cancel.cancel)
              : null,
        ),
      _Shown(:final image) => Semantics(
          container: true,
          image: true,
          label: label,
          value: image.text.isEmpty ? noPageText : image.text,
          child: ExcludeSemantics(
            child: AspectRatio(
              aspectRatio: image.image.width / image.image.height,
              child: RawImage(image: image.image, fit: BoxFit.contain),
            ),
          ),
        ),
      _NotShown(:final failed) => _Message(
          icon: failed ? Icons.error_outline : Icons.stop_circle_outlined,
          title: failed ? pageFailed : pageCancelled,
          body: label,
          action: OutlinedButton(
            style: OutlinedButton.styleFrom(
              foregroundColor: context.palette.text,
              side: BorderSide(color: context.palette.outline),
            ),
            onPressed: _render,
            child: Text(failed ? 'Try again' : 'Show page'),
          ),
        ),
    };
    return SingleChildScrollView(
      padding: const EdgeInsets.all(Space.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.notices.isNotEmpty) ...[
            DocumentNotices(widget.notices),
            const SizedBox(height: Space.lg),
          ],
          page,
        ],
      ),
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
  });

  final String title;
  final String? body;
  final IconData? icon;
  final bool busy;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    return _Centered(
      child: Column(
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
      ),
    );
  }
}
