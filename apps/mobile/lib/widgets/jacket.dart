import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/palette.dart';
import '../theme/tokens.dart';
import 'shapes.dart';

/// Something the jacket can do.
@immutable
class JacketAction {
  const JacketAction(this.label, this.onPressed);

  final String label;

  /// Null while it can't be done.
  final VoidCallback? onPressed;
}

/// The jacket at the bottom of a screen: its main action, with the coat
/// button, and at most one other on the left. Use it as a [Scaffold]'s bottom
/// bar.
class JacketBar extends StatelessWidget {
  const JacketBar(this.action, {super.key, this.second, this.ground});

  final JacketAction action;
  final JacketAction? second;

  /// What is above the jacket's edge: the sheet, unless the screen is a desk.
  final Color? ground;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final off = action.onPressed == null;
    final onJacket = off ? palette.textSecondary : Colors.white;
    final second = this.second;

    final mainStyle = (second == null ? text.titleLarge : text.titleMedium)
        ?.copyWith(fontWeight: FontWeight.w700);

    final main = _Press(
      action: action,
      builder: (turned) => Row(
        children: [
          Expanded(
            child: Text(
              action.label,
              style: mainStyle?.copyWith(color: onJacket),
            ),
          ),
          const SizedBox(width: Space.md),
          AnimatedRotation(
            turns: turned ? 0.25 : 0,
            duration: Motion.of(context, Motion.quick),
            curve: Curves.easeOut,
            child: CustomPaint(
              size: const Size.square(_button),
              painter: CoatButtonPainter(ring: off ? palette.outline : null),
            ),
          ),
        ],
      ),
    );

    final other = second == null
        ? null
        : _Press(
            action: second,
            builder: (_) => Align(
              alignment: Alignment.centerLeft,
              child: Text(
                second.label,
                style: text.titleMedium?.copyWith(
                  color: off
                      ? (second.onPressed == null
                          ? palette.textSecondary
                          : palette.text)
                      : second.onPressed == null
                          ? Colors.white70
                          : Colors.white,
                ),
              ),
            ),
          );
    final divider = BorderSide(color: off ? palette.outline : palette.lapel);

    return _JacketFrame(
      off: off,
      ground: ground,
      child: other == null
          ? main
          : LayoutBuilder(builder: (context, box) {
              // Side by side if both fit on one line, else one over the other.
              final left = widthOf(context, second!.label, text.titleMedium) +
                  _sides +
                  1;
              final right = widthOf(context, action.label, mainStyle) +
                  _sides +
                  Space.md +
                  _button;
              return left + right > box.maxWidth
                  ? Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        DecoratedBox(
                          decoration: BoxDecoration(
                            border: Border(bottom: divider),
                          ),
                          child: other,
                        ),
                        main,
                      ],
                    )
                  : IntrinsicHeight(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          SizedBox(
                            width: math.max(
                              left,
                              math.min(132, box.maxWidth - right),
                            ),
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                border: Border(right: divider),
                              ),
                              child: other,
                            ),
                          ),
                          Expanded(child: main),
                        ],
                      ),
                    );
            }),
    );
  }

  static const _sides = 2 * Space.xl;
  static const _button = 28.0;
}

/// The jacket itself, [child] on it, clear of the system's gesture bar.
class _JacketFrame extends StatelessWidget {
  const _JacketFrame({required this.child, this.off = false, this.ground});

  final Widget child;
  final bool off;
  final Color? ground;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return Material(
      type: MaterialType.transparency,
      child: CustomPaint(
        painter: HemPainter(
          jacket: off ? palette.tint : palette.jacket,
          lapel: off ? null : palette.lapel,
          ground: ground ?? palette.background,
        ),
        child: Padding(
          padding: EdgeInsets.only(
            top: HemPainter.height - 4,
            bottom:
                math.max(MediaQuery.viewPaddingOf(context).bottom, Space.lg),
          ),
          child: child,
        ),
      ),
    );
  }
}

/// A part of the jacket that can be pressed.
class _Press extends StatefulWidget {
  const _Press({required this.action, required this.builder});

  final JacketAction action;
  final Widget Function(bool pressed) builder;

  @override
  State<_Press> createState() => _PressState();
}

class _PressState extends State<_Press> {
  var _pressed = false;

  @override
  Widget build(BuildContext context) {
    final onPressed = widget.action.onPressed;
    return MergeSemantics(
      child: Semantics(
        button: true,
        enabled: onPressed != null,
        child: InkWell(
          onTap: onPressed,
          onHighlightChanged: (pressed) => setState(() => _pressed = pressed),
          splashColor: Colors.white24,
          highlightColor: Colors.white10,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: tapTarget),
            child: Padding(
              padding:
                  const EdgeInsets.symmetric(horizontal: Space.xl, vertical: 2),
              child: widget.builder(_pressed),
            ),
          ),
        ),
      ),
    );
  }
}

/// The jacket with the three places of the app: Papers, the badge that scans,
/// and Tools.
class JacketTabs extends StatelessWidget {
  const JacketTabs({
    super.key,
    required this.tools,
    required this.onPapers,
    required this.onTools,
    required this.onScan,
    this.ground,
  });

  /// Whether Tools is the open tab; else Papers is.
  final bool tools;
  final VoidCallback onPapers;
  final VoidCallback onTools;

  /// Null where the scanner can't run.
  final VoidCallback? onScan;
  final Color? ground;

  static const _badge = Size(66, 80);

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    Widget tab(String label, bool selected, VoidCallback onTap) => Expanded(
          child: MergeSemantics(
            child: Semantics(
              button: true,
              selected: selected,
              child: InkWell(
                onTap: onTap,
                splashColor: Colors.white24,
                highlightColor: Colors.white10,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: tapTarget),
                  child: Center(
                    // No higher than it needs: the jacket is as high as this.
                    heightFactor: 1,
                    child: AnimatedContainer(
                      duration: Motion.of(context, Motion.quick),
                      decoration: BoxDecoration(
                        border: Border(
                          bottom: BorderSide(
                            width: 3,
                            color: selected ? Cloth.badge : Colors.transparent,
                          ),
                        ),
                      ),
                      child: Text(
                        label,
                        maxLines: 1,
                        // The badge stands between them, so very large text
                        // stops growing here.
                        textScaler: MediaQuery.textScalerOf(context)
                            .clamp(maxScaleFactor: 1.4),
                        style: text.bodyLarge?.copyWith(
                          color: Colors.white,
                          fontWeight:
                              selected ? FontWeight.w700 : FontWeight.w400,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
    final bar = Stack(
      alignment: Alignment.topCenter,
      children: [
        _JacketFrame(
          ground: ground,
          child: Row(
            children: [
              tab('Papers', !tools, onPapers),
              // Wider than the badge, so each word stands in its own corner.
              const SizedBox(width: 152),
              tab('Tools', tools, onTools),
            ],
          ),
        ),
        Positioned(
          top: Space.sm,
          child: MergeSemantics(
            child: Semantics(
              button: true,
              enabled: onScan != null,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onScan,
                child: CustomPaint(
                  size: _badge,
                  painter: const _ScanBadge(),
                  child: SizedBox.fromSize(
                    size: _badge,
                    child: Opacity(
                      opacity: onScan == null ? 0.5 : 1,
                      child: Column(
                        children: [
                          const SizedBox(height: 14),
                          const Icon(
                            Icons.photo_camera_outlined,
                            color: Cloth.ink,
                          ),
                          Text(
                            'Scan',
                            textScaler: TextScaler.noScaling,
                            style: text.labelLarge?.copyWith(color: Cloth.ink),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
    // It covers the bottom of every tab, whatever the tab says about it.
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: const SystemUiOverlayStyle(
        systemNavigationBarIconBrightness: Brightness.light,
      ),
      sized: false,
      child: bar,
    );
  }
}

class _ScanBadge extends CustomPainter {
  const _ScanBadge();

  @override
  void paint(Canvas canvas, Size size) {
    canvas
      ..save()
      ..scale(size.width / 12, size.height / 14.5)
      ..translate(6, 7);
    paintBadge(canvas);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_ScanBadge old) => false;
}

/// A page, [width] wide, as it is or in the jacket.
///
/// [child] is the picture of the page; without one it is a blank page with
/// ruled lines, which is how a document on guard is always shown in a list.
/// [closed] goes from 0, the jacket standing open, to 1, shut.
class DressedPage extends StatelessWidget {
  const DressedPage({
    super.key,
    required this.width,
    this.child,
    this.aspectRatio = pageAspect,
    this.jacket = false,
    this.closed = 1,
    this.badge = true,
  });

  /// A4, and the shape of a page not seen yet.
  static const pageAspect = 210 / 297;

  final double width;
  final Widget? child;
  final double aspectRatio;
  final bool jacket;
  final double closed;
  final bool badge;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return SizedBox(
      width: width,
      height: width / aspectRatio,
      child: CustomPaint(
        foregroundPainter: jacket
            ? _DressPainter(
                jacket: palette.jacket,
                lapel: palette.lapel,
                open: (1 - closed) * 12,
                badge: badge,
              )
            : null,
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: const BoxDecoration(
            border: Border.fromBorderSide(
              BorderSide(color: Color(0x5514233C)),
            ),
          ),
          child: ColoredBox(
            color: Cloth.paper,
            child: child ?? const CustomPaint(painter: _CoverPainter()),
          ),
        ),
      ),
    );
  }
}

class _DressPainter extends CustomPainter {
  const _DressPainter({
    required this.jacket,
    required this.lapel,
    required this.open,
    required this.badge,
  });

  final Color jacket;
  final Color lapel;
  final double open;
  final bool badge;

  @override
  void paint(Canvas canvas, Size size) {
    canvas
      ..save()
      ..scale(size.width / 56, size.height / 80)
      ..translate(-20, -8);
    paintJacket(
      canvas,
      jacket: jacket,
      lapel: lapel,
      open: open,
      badge: badge,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_DressPainter old) =>
      old.open != open ||
      old.jacket != jacket ||
      old.lapel != lapel ||
      old.badge != badge;
}

/// Lines in place of writing.
class _CoverPainter extends CustomPainter {
  const _CoverPainter();

  @override
  void paint(Canvas canvas, Size size) {
    canvas
      ..save()
      ..scale(size.width / 210, size.height / 297)
      ..drawPath(
        shape('M58 42H152M44 72H166M62 102H148'),
        strokeOf(Cloth.rule, 11),
      )
      ..restore();
  }

  @override
  bool shouldRepaint(_CoverPainter old) => false;
}
