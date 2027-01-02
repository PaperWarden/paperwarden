import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/palette.dart';
import '../theme/tokens.dart';
import 'jacket.dart';
import 'paper.dart';
import 'shapes.dart';

/// Status- and navigation-bar icons that can be read on the field and the
/// jacket.
SystemUiOverlayStyle overlayStyle(Palette palette, {required bool jacket}) {
  final night = palette.brightness == Brightness.dark;
  return SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: night ? Brightness.light : Brightness.dark,
    statusBarBrightness: night ? Brightness.dark : Brightness.light,
    systemNavigationBarColor: Colors.transparent,
    systemNavigationBarDividerColor: Colors.transparent,
    systemNavigationBarContrastEnforced: false,
    systemNavigationBarIconBrightness:
        night || jacket ? Brightness.light : Brightness.dark,
  );
}

/// Titles are large already, so they grow less than the text under them, and
/// their longest words still fit on one line.
TextScaler titleScaler(BuildContext context, double most) =>
    MediaQuery.textScalerOf(context).clamp(maxScaleFactor: most);

/// Keeps [child] clear of a camera or a clock at the side of the screen. Every
/// screen and the jacket do; only their colours go on behind it.
class ClearOfSides extends StatelessWidget {
  const ClearOfSides({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) =>
      SafeArea(top: false, bottom: false, child: child);
}

/// Closes the screen [context] is on, once. After a wait a second tap can ask
/// again, and must not close the screen under it.
void closeScreen(BuildContext context) {
  if (ModalRoute.of(context)?.isCurrent ?? false) Navigator.of(context).pop();
}

/// Back, or a cross where what is on screen would be given up.
enum Leading { back, close, none }

Widget? _leading(BuildContext context, Leading leading, Color color) {
  if (leading == Leading.none || !Navigator.canPop(context)) return null;
  final close = leading == Leading.close;
  return IconButton(
    tooltip: close
        ? MaterialLocalizations.of(context).closeButtonTooltip
        : MaterialLocalizations.of(context).backButtonTooltip,
    color: color,
    icon: Icon(close ? Icons.close : Icons.arrow_back),
    onPressed: () => Navigator.maybePop(context),
  );
}

/// A screen that is a sheet of paper, with a folded corner. For choosing and
/// filling in.
///
/// The title scrolls away with [children] or [slivers]; the corner and the
/// icons stay.
class SheetScreen extends StatelessWidget {
  const SheetScreen({
    super.key,
    required this.title,
    this.children = const [],
    this.slivers = const [],
    this.leading = Leading.back,
    this.actions = const [],
    this.jacket,
    this.above,
    this.fill,
    this.controller,
    this.padded = true,
  });

  final String title;
  final List<Widget> children;

  /// After [children], for long lists and grids.
  final List<Widget> slivers;
  final Leading leading;
  final List<Widget> actions;

  /// The jacket, usually a `JacketBar`.
  final Widget? jacket;

  /// Stays above the jacket, such as the buttons for a chosen page.
  final Widget? above;

  /// Takes the room that is left under everything, down behind the jacket,
  /// which must then have no ground of its own.
  final Widget? fill;
  final ScrollController? controller;

  /// Whether [children] and [slivers] keep away from the sheet's edges.
  final bool padded;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final back = _leading(context, leading, palette.text);
    final bar = back != null || actions.isNotEmpty;
    final bottom = [
      if (above != null) ClearOfSides(child: above!),
      if (jacket != null) jacket!,
    ];
    final sides = EdgeInsets.symmetric(horizontal: padded ? Space.xl : 0);
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlayStyle(palette, jacket: jacket != null),
      child: Scaffold(
        backgroundColor: palette.background,
        extendBody: fill != null,
        bottomNavigationBar: bottom.isEmpty
            ? null
            : Column(mainAxisSize: MainAxisSize.min, children: bottom),
        body: Column(
          children: [
            ColoredBox(
              color: palette.field,
              child: SizedBox(
                width: double.infinity,
                height: MediaQuery.viewPaddingOf(context).top,
              ),
            ),
            Expanded(
              child: CustomPaint(
                painter: CornerPainter(
                  field: palette.field,
                  sheet: palette.background,
                  fold: palette.fold,
                ),
                child: ClearOfSides(
                    child: Column(
                  children: [
                    if (bar)
                      Padding(
                        padding: const EdgeInsets.only(
                          left: Space.sm,
                          right: CornerPainter.side,
                        ),
                        child: Row(
                          children: [
                            if (back != null) back,
                            const Spacer(),
                            ...actions,
                            // A word stands clear of the fold; an icon has
                            // room around it already.
                            if (actions.lastOrNull is LinkButton)
                              const SizedBox(width: Space.lg),
                          ],
                        ),
                      )
                    else
                      const SizedBox(height: Space.lg),
                    Expanded(
                      child: CustomScrollView(
                        controller: controller,
                        keyboardDismissBehavior:
                            ScrollViewKeyboardDismissBehavior.onDrag,
                        slivers: [
                          SliverToBoxAdapter(
                            child: Padding(
                              padding: EdgeInsets.fromLTRB(
                                Space.xl,
                                0,
                                bar ? Space.xl : CornerPainter.side + Space.xs,
                                Space.md,
                              ),
                              child: Semantics(
                                header: true,
                                child: Text(
                                  title,
                                  textScaler: titleScaler(context, 1.6),
                                  style: text.headlineLarge,
                                ),
                              ),
                            ),
                          ),
                          if (children.isNotEmpty)
                            SliverPadding(
                              padding: sides,
                              sliver: SliverList.list(children: children),
                            ),
                          for (final sliver in slivers)
                            SliverPadding(padding: sides, sliver: sliver),
                          if (fill != null)
                            SliverFillRemaining(
                              hasScrollBody: false,
                              child: fill,
                            )
                          else
                            SliverToBoxAdapter(
                              child: SizedBox(
                                height: Space.xxl +
                                    (bottom.isEmpty
                                        ? MediaQuery.viewPaddingOf(context)
                                            .bottom
                                        : 0),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                )),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A screen that is a desk in the uniform's colour, with a document on it.
/// For looking at pages.
class DeskScreen extends StatelessWidget {
  const DeskScreen({
    super.key,
    this.title,
    this.titleWidget,
    required this.child,
    this.leading = Leading.back,
    this.leadingWidget,
    this.actions = const [],
    this.jacket,
    this.extend = false,
  }) : assert(title != null || titleWidget != null, 'a desk has a title');

  final String? title;

  /// In place of [title], such as a field to search in.
  final Widget? titleWidget;
  final Widget child;
  final Leading leading;
  final Widget? leadingWidget;
  final List<Widget> actions;
  final Widget? jacket;

  /// Whether [child] goes on behind the jacket, which must then have no
  /// ground of its own.
  final bool extend;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final back = leadingWidget ?? _leading(context, leading, palette.onField);
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlayStyle(palette, jacket: jacket != null),
      child: Scaffold(
        backgroundColor: palette.field,
        extendBody: extend,
        bottomNavigationBar: jacket,
        body: IconTheme.merge(
          data: IconThemeData(color: palette.onField),
          child: DefaultTextStyle.merge(
            style: TextStyle(color: palette.onField),
            child: ClearOfSides(
                child: Column(
              children: [
                SizedBox(height: MediaQuery.viewPaddingOf(context).top),
                ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 56),
                  child: Padding(
                    padding: EdgeInsets.only(
                      left: back == null ? Space.xl : Space.sm,
                      right: Space.sm,
                    ),
                    child: IconButtonTheme(
                      data: IconButtonThemeData(
                        style: IconButton.styleFrom(
                          foregroundColor: palette.onField,
                          disabledForegroundColor:
                              palette.onField.withValues(alpha: 0.5),
                          shape: const RoundedRectangleBorder(),
                          minimumSize: const Size.square(tapTarget),
                        ),
                      ),
                      child: Row(
                        children: [
                          if (back != null) ...[
                            back,
                            const SizedBox(width: Space.xs),
                          ],
                          Expanded(
                            child: titleWidget ??
                                _DeskTitle(
                                  title!,
                                  large: text.titleLarge,
                                  small: text.titleMedium,
                                  color: palette.onField,
                                ),
                          ),
                          ...actions,
                          // A word ends where the page does; an icon has room
                          // around it already.
                          if (actions.lastOrNull is LinkButton)
                            const SizedBox(width: Space.md),
                        ],
                      ),
                    ),
                  ),
                ),
                Expanded(child: child),
              ],
            )),
          ),
        ),
      ),
    );
  }
}

/// One line, or two smaller ones, which fit the same bar.
class _DeskTitle extends StatelessWidget {
  const _DeskTitle(
    this.title, {
    required this.large,
    required this.small,
    required this.color,
  });

  final String title;
  final TextStyle? large;
  final TextStyle? small;
  final Color color;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, box) {
          final scaler = titleScaler(context, 1.4);
          final fits = widthOf(context, title, large, scaler) <= box.maxWidth;
          return Semantics(
            header: true,
            child: Text(
              title,
              textScaler: fits ? scaler : titleScaler(context, 1.25),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: (fits ? large : small?.copyWith(height: 1.3))
                  ?.copyWith(color: color, fontWeight: large?.fontWeight),
            ),
          );
        },
      );
}

/// A desk with a document standing on it, behind the edge of a sheet. For
/// looking at a page and choosing what to do with it.
class StageScreen extends StatelessWidget {
  const StageScreen({
    super.key,
    required this.title,
    required this.page,
    required this.height,
    required this.children,
    this.leading = Leading.back,
    this.actions = const [],
    this.jacket,
    this.corner = false,
  });

  final String title;

  /// The document, and how much of the desk it gets.
  final Widget page;
  final double height;
  final List<Widget> children;
  final Leading leading;
  final List<Widget> actions;
  final Widget? jacket;

  /// Whether the sheet's folded corner shows.
  final bool corner;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final inset =
        jacket == null ? MediaQuery.viewPaddingOf(context).bottom : 0.0;
    return DeskScreen(
      title: title,
      leading: leading,
      actions: actions,
      jacket: jacket,
      child: CustomScrollView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        slivers: [
          SliverToBoxAdapter(
            child: ClipRect(
              child: SizedBox(
                height: height,
                child: OverflowBox(
                  alignment: Alignment.topCenter,
                  maxHeight: double.infinity,
                  // Its own width, not the desk's.
                  child: Center(heightFactor: 1, child: page),
                ),
              ),
            ),
          ),
          SliverFillRemaining(
            hasScrollBody: false,
            child: CustomPaint(
              painter: corner
                  ? CornerPainter(
                      field: null,
                      sheet: palette.background,
                      fold: palette.fold,
                    )
                  : PlainPainter(palette.background),
              child: Material(
                type: MaterialType.transparency,
                textStyle: Theme.of(context).textTheme.bodyMedium,
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    Space.xl,
                    corner ? 18 : Space.md,
                    Space.xl,
                    Space.xxl + inset,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: children,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// A short sheet of paper over the screen, with [title] and ruled rows, and
/// maybe a [jacket].
Future<T?> showPaperSheet<T>(
  BuildContext context, {
  required String title,
  String? note,
  required List<Widget> Function(BuildContext sheet) children,
  Widget Function(BuildContext sheet)? jacket,
  bool rule = true,
  bool large = false,
}) =>
    showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheet) {
        final palette = sheet.palette;
        final text = Theme.of(sheet).textTheme;
        final media = MediaQuery.of(sheet);
        return Padding(
          padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
          child: CustomPaint(
            painter: CornerPainter(
              field: null,
              sheet: palette.background,
              fold: palette.fold,
            ),
            child: Material(
              type: MaterialType.transparency,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      padding: EdgeInsets.fromLTRB(
                        Space.xl,
                        Space.xl,
                        Space.xl,
                        jacket == null
                            ? Space.lg + media.viewPadding.bottom
                            : Space.lg,
                      ),
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(
                            right: CornerPainter.side,
                            bottom: Space.sm,
                          ),
                          child: Semantics(
                            header: true,
                            namesRoute: true,
                            child: Text(
                              title,
                              style:
                                  large ? text.headlineLarge : text.titleLarge,
                            ),
                          ),
                        ),
                        if (note != null)
                          Padding(
                            padding: const EdgeInsets.only(bottom: Space.sm),
                            child: Text(note),
                          ),
                        if (rule) Container(height: 2, color: palette.text),
                        ...children(sheet),
                      ],
                    ),
                  ),
                  if (jacket != null) jacket(sheet),
                ],
              ),
            ),
          ),
        );
      },
    );

/// Asks for one decision on a short sheet: true for [yes], false for [no],
/// null if it was put away.
Future<bool?> askOnPaper(
  BuildContext context, {
  required String title,
  required String message,
  required String yes,
  required String no,
}) =>
    showPaperSheet<bool>(
      context,
      title: title,
      note: message,
      rule: false,
      large: true,
      children: (sheet) => [
        LinkButton(
          no,
          onPressed: () => Navigator.of(sheet).pop(false),
          alignment: Alignment.centerLeft,
        ),
      ],
      jacket: (sheet) => JacketBar(
        JacketAction(yes, () => Navigator.of(sheet).pop(true)),
      ),
    );
