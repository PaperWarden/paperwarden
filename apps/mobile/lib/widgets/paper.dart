import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import 'jacket.dart';

/// A bold label over a group of rows, with a rule under it.
class SectionLabel extends StatelessWidget {
  const SectionLabel(
    this.label, {
    super.key,
    this.first = false,
    this.rule = true,
  });

  final String label;

  /// Whether nothing is above it, so no space is needed there.
  final bool first;
  final bool rule;

  @override
  Widget build(BuildContext context) => Container(
        margin: EdgeInsets.only(top: first ? 0 : Space.xxl),
        padding: EdgeInsets.only(bottom: rule ? 6 : Space.sm),
        decoration: rule
            ? BoxDecoration(
                border: Border(
                  bottom: BorderSide(color: context.palette.text, width: 2),
                ),
              )
            : null,
        alignment: Alignment.centerLeft,
        child: Semantics(
          header: true,
          child: Text(label, style: Theme.of(context).textTheme.labelLarge),
        ),
      );
}

/// A line across the sheet that starts a list without a label.
class ThickRule extends StatelessWidget {
  const ThickRule({super.key});

  @override
  Widget build(BuildContext context) =>
      Container(height: 2, color: context.palette.text);
}

/// An underlined word that does something.
class LinkButton extends StatelessWidget {
  const LinkButton(
    this.label, {
    super.key,
    required this.onPressed,
    this.color,
    this.alignment = Alignment.centerRight,
  });

  final String label;
  final VoidCallback? onPressed;
  final Color? color;

  /// Where the word stands in its 48-high target.
  final Alignment alignment;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final ink = onPressed == null
        ? palette.textSecondary
        : color ?? DefaultTextStyle.of(context).style.color ?? palette.text;
    return MergeSemantics(
      child: Semantics(
        button: true,
        enabled: onPressed != null,
        child: InkWell(
          onTap: onPressed,
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minHeight: tapTarget,
              minWidth: tapTarget,
            ),
            child: Align(
              alignment: alignment,
              widthFactor: 1,
              heightFactor: 1,
              child: Container(
                padding: const EdgeInsets.only(bottom: 1),
                decoration: BoxDecoration(
                  border: Border(
                    bottom: BorderSide(
                      color: onPressed == null ? Colors.transparent : ink,
                      width: 1.5,
                    ),
                  ),
                ),
                child: Text(
                  label,
                  style: Theme.of(context)
                      .textTheme
                      .titleSmall
                      ?.copyWith(color: ink),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// One ruled line of a list.
///
/// [link] is an underlined word for what a tap does, [value] plain text. A
/// row that can't be used here says why in [off] (`PRODUCT_INVARIANTS.md` 12).
class PaperRow extends StatelessWidget {
  const PaperRow({
    super.key,
    required this.title,
    this.note,
    this.leading,
    this.value,
    this.link,
    this.trailing = const [],
    this.onTap,
    this.off,
    this.line = true,
    this.page = false,
    this.strong = true,
    this.maxLines,
  });

  final String title;
  final String? note;
  final Widget? leading;
  final String? value;
  final String? link;

  /// Buttons of their own, outside the row's tap.
  final List<Widget> trailing;
  final VoidCallback? onTap;
  final String? off;

  /// The thin rule under it.
  final bool line;

  /// Whether [leading] is a page standing on the rule.
  final bool page;

  /// Whether the title is a name rather than a sentence.
  final bool strong;
  final int? maxLines;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final quiet = text.bodySmall?.copyWith(color: palette.textSecondary);
    final enabled = off == null && onTap != null;
    final side = off ?? value;
    final large = largeText(context);
    final words = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          title,
          maxLines: maxLines,
          overflow: maxLines == null ? null : TextOverflow.ellipsis,
          style: (strong ? text.titleMedium : text.bodyLarge)
              ?.copyWith(color: off == null ? null : palette.textSecondary),
        ),
        if (note != null && note!.isNotEmpty) Text(note!, style: quiet),
        if (large && side != null) Text(side, style: quiet),
      ],
    );
    final content = Row(
      crossAxisAlignment:
          page ? CrossAxisAlignment.end : CrossAxisAlignment.center,
      children: [
        if (leading != null) ...[leading!, const SizedBox(width: Space.lg)],
        Expanded(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: page ? 71 : 55),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 7),
              child: Align(alignment: Alignment.centerLeft, child: words),
            ),
          ),
        ),
        if (!large && side != null)
          Flexible(
            flex: 0,
            child: Container(
              constraints: BoxConstraints(
                minHeight: page ? 71 : 55,
                maxWidth: 170,
              ),
              padding: const EdgeInsets.only(left: Space.sm),
              alignment: Alignment.centerRight,
              child: Text(side, textAlign: TextAlign.right, style: quiet),
            ),
          ),
        if (link != null)
          Padding(
            padding: const EdgeInsets.only(left: Space.sm),
            child: SizedBox(
              height: page ? 71 : 55,
              child: Center(child: _Underlined(link!, on: enabled)),
            ),
          ),
      ],
    );
    final tappable = MergeSemantics(
      child: Semantics(
        button: onTap != null || off != null,
        enabled: onTap != null || off != null ? enabled : null,
        child: onTap == null
            ? content
            : InkWell(onTap: enabled ? onTap : null, child: content),
      ),
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        border: line ? Border(bottom: BorderSide(color: palette.line)) : null,
      ),
      child: trailing.isEmpty
          ? tappable
          : Row(children: [Expanded(child: tappable), ...trailing]),
    );
  }
}

class _Underlined extends StatelessWidget {
  const _Underlined(this.label, {required this.on});

  final String label;
  final bool on;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final ink = on ? palette.text : palette.textSecondary;
    return Container(
      padding: const EdgeInsets.only(bottom: 1),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: on ? ink : Colors.transparent, width: 1.5),
        ),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.titleSmall?.copyWith(color: ink),
      ),
    );
  }
}

/// A box that is ticked or not.
class TickBox extends StatelessWidget {
  const TickBox(this.on, {super.key, this.enabled = true});

  final bool on;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final edge = on ? palette.fill : palette.outline;
    return AnimatedContainer(
      duration: Motion.of(context, Motion.quick),
      width: 26,
      height: 26,
      decoration: BoxDecoration(
        color: on ? palette.fill : palette.background,
        border: Border.all(
          color: enabled ? edge : palette.line,
          width: 2,
        ),
      ),
      child: on ? Icon(Icons.check, size: 20, color: palette.onFill) : null,
    );
  }
}

/// A row with a [TickBox]. Screen readers hear it as on or off.
class TickRow extends StatelessWidget {
  const TickRow({
    super.key,
    required this.title,
    this.note,
    required this.on,
    required this.onChanged,
    this.trailing = const [],
    this.line = true,
  });

  final String title;
  final String? note;
  final bool on;

  /// Null while it can't be changed.
  final ValueChanged<bool>? onChanged;
  final List<Widget> trailing;
  final bool line;

  @override
  Widget build(BuildContext context) {
    final onChanged = this.onChanged;
    return _ChoiceRow(
      mark: TickBox(on, enabled: onChanged != null),
      title: title,
      note: note,
      onTap: onChanged == null ? null : () => onChanged(!on),
      semantics: (child) => Semantics(
        toggled: on,
        enabled: onChanged != null,
        child: child,
      ),
      trailing: trailing,
      line: line,
    );
  }
}

/// A row with a ring, one of several of which one is chosen.
class ChoiceRow extends StatelessWidget {
  const ChoiceRow({
    super.key,
    required this.title,
    this.note,
    required this.chosen,
    required this.onTap,
    this.line = true,
  });

  final String title;
  final String? note;
  final bool chosen;
  final VoidCallback? onTap;
  final bool line;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return _ChoiceRow(
      mark: AnimatedContainer(
        duration: Motion.of(context, Motion.quick),
        width: 26,
        height: 26,
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(
            color: chosen ? palette.fill : palette.outline,
            width: 2,
          ),
        ),
        child: chosen
            ? DecoratedBox(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: palette.fill,
                ),
              )
            : null,
      ),
      title: title,
      note: note,
      onTap: onTap,
      semantics: (child) => Semantics(
        inMutuallyExclusiveGroup: true,
        checked: chosen,
        enabled: onTap != null,
        child: child,
      ),
      line: line,
    );
  }
}

class _ChoiceRow extends StatelessWidget {
  const _ChoiceRow({
    required this.mark,
    required this.title,
    required this.note,
    required this.onTap,
    required this.semantics,
    this.trailing = const [],
    required this.line,
  });

  final Widget mark;
  final String title;
  final String? note;
  final VoidCallback? onTap;
  final Widget Function(Widget child) semantics;
  final List<Widget> trailing;
  final bool line;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final row = MergeSemantics(
      child: semantics(
        InkWell(
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 55),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 7),
              child: Row(
                children: [
                  mark,
                  const SizedBox(width: Space.lg),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          title,
                          style: text.titleMedium?.copyWith(
                            color: onTap == null ? palette.textSecondary : null,
                          ),
                        ),
                        if (note != null)
                          Text(
                            note!,
                            style: text.bodySmall
                                ?.copyWith(color: palette.textSecondary),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        border: line ? Border(bottom: BorderSide(color: palette.line)) : null,
      ),
      child: trailing.isEmpty
          ? row
          : Row(children: [Expanded(child: row), ...trailing]),
    );
  }
}

/// Joined cells of which one is chosen: filled, bold and ticked.
class CellBar<T> extends StatelessWidget {
  const CellBar({
    super.key,
    required this.values,
    required this.label,
    required this.chosen,
    required this.onChosen,
  });

  final List<T> values;
  final String Function(T value) label;
  final T chosen;
  final ValueChanged<T>? onChosen;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final large = largeText(context);
    Widget cell(int index) {
      final value = values[index];
      final on = value == chosen;
      final edge = BorderSide(color: palette.outline);
      return MergeSemantics(
        child: Semantics(
          inMutuallyExclusiveGroup: true,
          checked: on,
          enabled: onChosen != null,
          child: InkWell(
            onTap: onChosen == null ? null : () => onChosen!(value),
            child: AnimatedContainer(
              duration: Motion.of(context, Motion.quick),
              constraints: const BoxConstraints(minHeight: tapTarget),
              padding: const EdgeInsets.symmetric(
                horizontal: Space.xs,
                vertical: Space.sm,
              ),
              decoration: BoxDecoration(
                color: on ? palette.fill : palette.fill.withValues(alpha: 0),
                border: index == 0
                    ? null
                    : large
                        ? Border(top: edge)
                        : Border(left: edge),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  if (on) ...[
                    Icon(Icons.check, size: 16, color: palette.onFill),
                    const SizedBox(width: Space.xs),
                  ],
                  Flexible(
                    child: Text(
                      label(value),
                      textAlign: TextAlign.center,
                      style: on
                          ? text.titleSmall?.copyWith(color: palette.onFill)
                          : text.bodySmall,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(border: Border.all(color: palette.outline)),
      child: large
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [for (var i = 0; i < values.length; i++) cell(i)],
            )
          : IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < values.length; i++)
                    Expanded(child: cell(i)),
                ],
              ),
            ),
    );
  }
}

/// Fields under each other that share their edges, as on a printed form.
class JoinedFields extends StatelessWidget {
  const JoinedFields({super.key, required this.children});

  final List<Widget> children;

  /// [field] as it is under another one.
  static Widget under(BuildContext context, Widget field) {
    final theme = Theme.of(context);
    final palette = context.palette;
    return Theme(
      data: theme.copyWith(
        inputDecorationTheme: theme.inputDecorationTheme.copyWith(
          enabledBorder:
              BoxBorderSide(BorderSide(color: palette.outline), joined: true),
          disabledBorder:
              BoxBorderSide(BorderSide(color: palette.line), joined: true),
        ),
      ),
      child: field,
    );
  }

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (index, child) in children.indexed)
            index == 0 ? child : under(context, child),
        ],
      );
}

/// Quiet text that explains what is above it.
class Hint extends StatelessWidget {
  const Hint(this.text, {super.key, this.top = Space.md});

  final String text;
  final double top;

  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.only(top: top),
        child: Text(
          text,
          style: Theme.of(context)
              .textTheme
              .bodySmall
              ?.copyWith(color: context.palette.textSecondary),
        ),
      );
}

/// A paragraph that must not be missed, which starts with its point in bold.
class Remark extends StatelessWidget {
  const Remark(this.lead, this.text, {super.key, this.top = Space.xl});

  final String lead;
  final String text;
  final double top;

  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.only(top: top),
        child: Text.rich(
          TextSpan(children: [
            TextSpan(
              text: lead,
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
            if (text.isNotEmpty) TextSpan(text: ' $text'),
          ]),
          style: Theme.of(context).textTheme.bodySmall,
        ),
      );
}

/// What went wrong, read out as it appears.
class Mistake extends StatelessWidget {
  const Mistake(this.text, {super.key, this.top = 10, this.large = false});

  final String text;
  final double top;

  /// In the size of the sentence it takes the place of.
  final bool large;

  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.only(top: top),
        child: Semantics(
          liveRegion: true,
          child: Text(
            text,
            style: (large
                    ? Theme.of(context).textTheme.titleMedium
                    : Theme.of(context).textTheme.titleSmall)
                ?.copyWith(color: context.palette.danger),
          ),
        ),
      );
}

/// A name and what it is, on one ruled line.
class FactRow extends StatelessWidget {
  const FactRow(this.name, this.value, {super.key, this.bad = false});

  final String name;
  final String value;
  final bool bad;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final strong =
        text.titleMedium?.copyWith(color: bad ? palette.danger : null);
    return Container(
      constraints: const BoxConstraints(minHeight: 56),
      padding: const EdgeInsets.symmetric(vertical: 7),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: palette.line)),
      ),
      alignment: Alignment.centerLeft,
      child: MergeSemantics(
        child: largeText(context)
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [Text(name), Text(value, style: strong)],
              )
            : Row(
                children: [
                  Text(name),
                  const SizedBox(width: Space.lg),
                  Expanded(
                    child: Text(
                      value,
                      textAlign: TextAlign.right,
                      style: strong,
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

/// Folder tabs over a list.
class FolderTabs<T> extends StatelessWidget {
  const FolderTabs({
    super.key,
    required this.values,
    required this.label,
    required this.chosen,
    required this.onChosen,
  });

  final List<T> values;
  final String Function(T value) label;
  final T chosen;
  final ValueChanged<T> onChosen;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    Widget tab(T value) {
      final on = value == chosen;
      return MergeSemantics(
        child: Semantics(
          button: true,
          selected: on,
          child: ClipPath(
            clipper: const _TabShape(),
            child: Material(
              color: on ? palette.background : palette.tab,
              child: InkWell(
                onTap: () => onChosen(value),
                child: Container(
                  constraints: const BoxConstraints(minHeight: tapTarget),
                  padding: const EdgeInsets.symmetric(
                    horizontal: _side,
                    vertical: Space.sm,
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    label(value),
                    maxLines: 1,
                    softWrap: false,
                    style: (on ? text.labelLarge : text.bodySmall)
                        ?.copyWith(color: palette.text),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, box) {
        // As wide as its word when chosen, so that choosing moves nothing.
        final widths = [
          for (final value in values)
            widthOf(context, label(value), text.labelLarge) + 2 * _side,
        ];
        final needed = widths.fold(
          Space.xs * (values.length - 1),
          (sum, width) => sum + width,
        );
        if (needed <= box.maxWidth) {
          return Row(
            spacing: Space.xs,
            children: [
              for (final (index, value) in values.indexed)
                Expanded(flex: widths[index].round(), child: tab(value)),
            ],
          );
        }
        return SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: Space.xs,
              children: [
                for (final value in values) IntrinsicWidth(child: tab(value)),
              ],
            ),
          ),
        );
      },
    );
  }

  static const _side = 12.0;
}

class _TabShape extends CustomClipper<Path> {
  const _TabShape();

  @override
  Path getClip(Size size) => Path()
    ..moveTo(9, 0)
    ..lineTo(size.width - 9, 0)
    ..lineTo(size.width, size.height)
    ..lineTo(0, size.height)
    ..close();

  @override
  bool shouldReclip(_TabShape old) => false;
}

/// Small pages in a row, filled as they are done.
class PageTally extends StatelessWidget {
  const PageTally(this.done, this.count, {super.key});

  final int done;
  final int count;

  /// More pages than this say nothing at a glance.
  static const most = 24;

  @override
  Widget build(BuildContext context) {
    final color = DefaultTextStyle.of(context).style.color!;
    return ExcludeSemantics(
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (var i = 0; i < count; i++)
            AnimatedContainer(
              duration: Motion.of(context, Motion.quick),
              width: 14,
              height: 20,
              decoration: BoxDecoration(
                color: i < done ? color : color.withValues(alpha: 0),
                border: Border.all(color: color, width: 1.5),
              ),
            ),
        ],
      ),
    );
  }
}

/// A page standing on the rule of a row: only its upper part shows.
class PageSlot extends StatelessWidget {
  const PageSlot({
    super.key,
    this.child,
    this.aspectRatio = DressedPage.pageAspect,
    this.jacket = false,
  });

  /// The picture of the page; without one it is blank.
  final Widget? child;
  final double aspectRatio;
  final bool jacket;

  static const width = 56.0;
  static const _height = 62.0;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
        child: ClipRect(
          child: SizedBox(
            width: width,
            height: _height,
            child: OverflowBox(
              alignment: Alignment.topCenter,
              maxHeight: double.infinity,
              child: DressedPage(
                width: width,
                // A wide page still fills its slot.
                aspectRatio: aspectRatio.clamp(0.4, width / _height),
                jacket: jacket,
                badge: false,
                child: child,
              ),
            ),
          ),
        ),
      );
}

/// A page to choose in a grid, with what it is under it. A chosen one has a
/// thick frame and a ticked box.
class PageChoice extends StatelessWidget {
  const PageChoice({
    super.key,
    required this.label,
    required this.child,
    this.chosen = false,
    this.onTap,
    this.semanticLabel,
  });

  final String label;

  /// The page itself, usually a [DressedPage].
  final Widget child;
  final bool chosen;
  final VoidCallback? onTap;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    return Semantics(
      button: onTap != null,
      selected: chosen,
      label: semanticLabel ?? label,
      excludeSemantics: true,
      onTap: onTap,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                child,
                if (chosen) ...[
                  Positioned(
                    left: -5,
                    top: -5,
                    right: -5,
                    bottom: -5,
                    child: IgnorePointer(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          border: Border.all(color: palette.fill, width: 3),
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    right: -9,
                    top: -9,
                    child: Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        color: palette.jacket,
                        border: Border.all(color: Colors.white, width: 2),
                      ),
                      child: const Icon(
                        Icons.check,
                        size: 20,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 6),
            Text(
              label,
              style: chosen ? text.labelLarge : text.bodySmall,
            ),
          ],
        ),
      ),
    );
  }
}

/// Shows a message at the bottom, in place of the one before it. It goes away
/// by itself, later the more there is to read.
void say(BuildContext context, String message, {SnackBarAction? action}) =>
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(message),
        action: action,
        duration: Duration(seconds: 4 + message.length ~/ 40),
        // Flutter would leave one with a button there for good.
        persist: false,
      ));
