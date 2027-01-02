import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../theme/palette.dart';
import '../theme/tokens.dart';
import 'first_page.dart';
import 'jacket.dart';
import 'paper.dart';
import 'screens.dart';

/// How pages stand in a grid: three in a row on a phone.
SliverGridDelegate pageGridDelegate(BuildContext context) {
  final wide = largeText(context);
  final side = wide ? 148.0 : 104.0;
  // The number under a page grows with the text size.
  final label = MediaQuery.textScalerOf(context).scale(20) + 6;
  return _PageGridDelegate(side, label);
}

class _PageGridDelegate extends SliverGridDelegate {
  const _PageGridDelegate(this.side, this.label);

  final double side;
  final double label;

  @override
  SliverGridLayout getLayout(constraints) {
    const gap = Space.lg;
    final width = constraints.crossAxisExtent;
    final count = ((width + gap) / side).floor().clamp(2, 12);
    final cell = (width - gap * (count - 1)) / count;
    final height = cell / (210 / 297) + label;
    return SliverGridRegularTileLayout(
      crossAxisCount: count,
      mainAxisStride: height + gap,
      crossAxisStride: cell + gap,
      childMainAxisExtent: height,
      childCrossAxisExtent: cell,
      reverseCrossAxis: false,
    );
  }

  @override
  bool shouldRelayout(_PageGridDelegate old) =>
      old.side != side || old.label != label;
}

/// A page of any shape, as large as fits where an upright one stands.
class FittedPage extends StatelessWidget {
  const FittedPage({super.key, required this.aspectRatio, this.child});

  final double aspectRatio;
  final Widget? child;

  @override
  Widget build(BuildContext context) => AspectRatio(
        aspectRatio: DressedPage.pageAspect,
        child: LayoutBuilder(
          builder: (context, box) => Center(
            child: DressedPage(
              width: aspectRatio >= DressedPage.pageAspect
                  ? box.maxWidth
                  : box.maxHeight * aspectRatio,
              aspectRatio: aspectRatio,
              child: child,
            ),
          ),
        ),
      );
}

/// Page 1 of the PDF at [path], for a grid of pages that are PDFs of their
/// own until they are put together.
class MadePage extends StatelessWidget {
  const MadePage(this.path, {super.key});

  final String path;

  @override
  Widget build(BuildContext context) => FirstPage(
        path,
        width: 110,
        builder: (context, page) => FittedPage(
          aspectRatio: aspectOf(page),
          child: page == null ? null : PagePicture(page),
        ),
      );
}

/// Offers to move the page at [index] of [count], or to remove it: what
/// dragging does, without dragging.
Future<void> showPageActions(
  BuildContext context, {
  required int index,
  required int count,
  required void Function(int from, int to) onMove,
  required void Function(int index) onRemove,
}) async {
  final act = await showPaperSheet<VoidCallback>(
    context,
    title: 'Page ${index + 1}',
    children: (sheet) {
      void choose(VoidCallback act) => Navigator.of(sheet).pop(act);
      return [
        PaperRow(
          title: 'Move earlier',
          off: index == 0 ? 'Already first' : null,
          onTap: () => choose(() => onMove(index, index - 1)),
        ),
        PaperRow(
          title: 'Move later',
          off: index == count - 1 ? 'Already last' : null,
          onTap: () => choose(() => onMove(index, index + 1)),
        ),
        PaperRow(
          title: 'Remove',
          onTap: () => choose(() => onRemove(index)),
        ),
      ];
    },
  );
  if (context.mounted) act?.call();
}

/// A page that can be held and dragged to another place in its grid.
class MovablePage extends StatefulWidget {
  const MovablePage({
    super.key,
    required this.index,
    required this.onMove,
    required this.child,
  });

  final int index;

  /// The page at the first index goes to the place of the second.
  final void Function(int from, int to) onMove;
  final Widget child;

  @override
  State<MovablePage> createState() => _MovablePageState();
}

class _MovablePageState extends State<MovablePage> {
  EdgeDraggingAutoScroller? _scroller;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scrollable = Scrollable.maybeOf(context);
    _scroller = scrollable == null
        ? null
        : EdgeDraggingAutoScroller(scrollable, velocityScalar: 20);
  }

  @override
  void dispose() {
    _scroller?.stopAutoScroll();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, box) => DragTarget<int>(
          onWillAcceptWithDetails: (details) => details.data != widget.index,
          onAcceptWithDetails: (details) =>
              widget.onMove(details.data, widget.index),
          builder: (context, waiting, _) => LongPressDraggable<int>(
            data: widget.index,
            maxSimultaneousDrags: 1,
            onDragUpdate: (details) => _scroller?.startAutoScrollIfNecessary(
              Rect.fromCenter(
                center: details.globalPosition,
                width: 20,
                height: 80,
              ),
            ),
            onDragEnd: (_) => _scroller?.stopAutoScroll(),
            feedback: SizedBox.fromSize(
              size: box.biggest,
              child: Material(
                type: MaterialType.transparency,
                child: widget.child,
              ),
            ),
            childWhenDragging: Opacity(opacity: 0.25, child: widget.child),
            child: AnimatedPadding(
              duration: Motion.of(context, Motion.quick),
              padding: EdgeInsets.all(waiting.isEmpty ? 0 : Space.sm),
              child: widget.child,
            ),
          ),
        ),
      );
}

/// What can be done with the chosen page, over the jacket. An action that
/// can't be done now is null.
class PageBar extends StatelessWidget {
  const PageBar(this.actions, {super.key});

  final List<(String, VoidCallback?)> actions;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final line = BorderSide(color: palette.line);
    Widget cell(int index, int columns) {
      final (label, onTap) = actions[index];
      return Expanded(
        child: MergeSemantics(
          child: Semantics(
            button: true,
            enabled: onTap != null,
            child: InkWell(
              onTap: onTap,
              child: Container(
                constraints: const BoxConstraints(minHeight: tapTarget),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  border: Border(
                    top: line,
                    left: index % columns == 0 ? BorderSide.none : line,
                  ),
                ),
                child: Text(
                  label,
                  style: text.titleSmall?.copyWith(
                    color: onTap == null ? palette.textSecondary : palette.text,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    final columns = largeText(context) ? 2 : actions.length;
    return Material(
      color: palette.background,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var row = 0; row < actions.length; row += columns)
            Row(
              children: [
                for (var i = row; i < row + columns; i++)
                  i < actions.length
                      ? cell(i, columns)
                      : const Expanded(child: SizedBox.shrink()),
              ],
            ),
        ],
      ),
    );
  }
}
