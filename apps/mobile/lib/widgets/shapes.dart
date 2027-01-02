import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/palette.dart';

final _paths = <String, Path>{};

/// The [Path] for SVG path [data], kept after the first use.
///
/// Reads only what PaperWarden's own drawings use (M H V L C S Q Z, either
/// case). It is for the constants in this app, never for a file's contents.
Path shape(String data) => _paths.putIfAbsent(data, () => _parse(data));

final _tokens = RegExp(r'[A-Za-z]|-?(?:\d+\.?\d*|\.\d+)');

Path _parse(String data) {
  final tokens = [for (final m in _tokens.allMatches(data)) m[0]!];
  final path = Path();
  var at = Offset.zero;
  var start = Offset.zero;
  var control = Offset.zero;
  var command = '';
  var i = 0;
  double next() => double.parse(tokens[i++]);
  while (i < tokens.length) {
    if (RegExp('[A-Za-z]').hasMatch(tokens[i])) command = tokens[i++];
    final relative = command == command.toLowerCase();
    final from = relative ? at : Offset.zero;
    Offset point() => from + Offset(next(), next());
    switch (command.toUpperCase()) {
      case 'M':
        at = start = point();
        path.moveTo(at.dx, at.dy);
        // Further pairs are lines.
        command = relative ? 'l' : 'L';
      case 'L':
        at = point();
        path.lineTo(at.dx, at.dy);
      case 'H':
        at = Offset(from.dx + next(), at.dy);
        path.lineTo(at.dx, at.dy);
      case 'V':
        at = Offset(at.dx, from.dy + next());
        path.lineTo(at.dx, at.dy);
      case 'C':
        final a = point();
        final b = point();
        final to = point();
        path.cubicTo(a.dx, a.dy, b.dx, b.dy, to.dx, to.dy);
        at = to;
        control = b;
      case 'S':
        final a = at * 2 - control;
        final b = point();
        final to = point();
        path.cubicTo(a.dx, a.dy, b.dx, b.dy, to.dx, to.dy);
        at = to;
        control = b;
      case 'Q':
        final a = point();
        final to = point();
        path.quadraticBezierTo(a.dx, a.dy, to.dx, to.dy);
        at = to;
      case 'Z':
        path.close();
        at = start;
      default:
        throw FormatException('no such path command', command);
    }
  }
  return path;
}

Paint fillOf(Color color) => Paint()..color = color;

Paint strokeOf(Color color, double width) => Paint()
  ..color = color
  ..style = PaintingStyle.stroke
  ..strokeWidth = width;

/// [path] as dashes of [on] with gaps as long.
Path dashed(Path path, double on) {
  final out = Path();
  for (final metric in path.computeMetrics()) {
    for (var d = 0.0; d < metric.length; d += on * 2) {
      out.addPath(
        metric.extractPath(d, math.min(d + on, metric.length)),
        Offset.zero,
      );
    }
  }
  return out;
}

const _shield = 'M0-7 6-4.8V.6Q6 5 0 7.5-6 5-6 .6V-4.8z';
const _shieldLines = 'M-2.8-1.6H2.8M-2.8 1.6H.8';

// The jacket, on the logo's 96 x 96 grid, over a page at x 20-76, y 8-88.
const _left = 'M20 24 48 60V88H20z';
const _leftLapel = 'M20 24 48 60 42 68 26 48 31 43 20 36z';
const _right = 'M76 24 48 60V88H76z';
const _rightLapel = 'M76 24 48 60 54 68 70 48 65 43 76 36z';
const _seam = 'M47.7 60h.6v28h-.6z';
const _page = 'M22 8H62L76 22V86Q76 88 74 88H22Q20 88 20 86V10Q20 8 22 8z';
const _pageFold = 'M62 8V20Q62 22 64 22H76z';
const _pageLines = 'M36 16H54M34 24H62M38 32H58';

/// The badge: a shield with two lines of writing, centred on the origin,
/// 12 x 14.5.
void paintBadge(Canvas canvas, {Color? lines, Color? edge}) {
  canvas.drawPath(shape(_shield), fillOf(Cloth.badge));
  if (edge != null) canvas.drawPath(shape(_shield), strokeOf(edge, 0.9));
  if (lines != null) {
    canvas.drawPath(shape(_shieldLines), strokeOf(lines, 1.5));
  }
}

/// The jacket on the logo's grid. [open] is how far each half stands from
/// its closed place, in grid units; buttons and badge come once it is shut.
void paintJacket(
  Canvas canvas, {
  required Color jacket,
  required Color lapel,
  double open = 0,
  bool badge = true,
}) {
  for (final (half, edge, side) in [
    (_left, _leftLapel, -open),
    (_right, _rightLapel, open),
  ]) {
    canvas
      ..save()
      ..translate(side, 0)
      ..drawPath(shape(half), fillOf(jacket))
      ..drawPath(shape(edge), fillOf(lapel))
      ..restore();
  }
  if (open > 0) return;
  canvas.drawPath(shape(_seam), fillOf(jacket));
  for (final y in const [74.0, 82.0]) {
    canvas.drawCircle(Offset(48, y), 2, fillOf(Cloth.badge));
  }
  if (!badge) return;
  canvas
    ..save()
    ..translate(65, 74);
  paintBadge(canvas, lines: jacket);
  canvas.restore();
}

/// PaperWarden's mark: a page in a warden's jacket.
class LogoPainter extends CustomPainter {
  const LogoPainter(this.uniform, {this.ground = true});

  final Uniform uniform;

  /// Whether the uniform's field is behind it, as in the app icon.
  final bool ground;

  @override
  void paint(Canvas canvas, Size size) {
    if (ground) canvas.drawRect(Offset.zero & size, fillOf(uniform.field));
    const side = 106.5;
    canvas
      ..save()
      ..scale(size.width / side, size.height / side)
      ..translate(5.25, 5.25)
      ..drawPath(shape(_page), fillOf(Cloth.paper))
      ..drawPath(shape(_pageFold), fillOf(Cloth.paperFold))
      ..drawPath(shape(_pageLines), strokeOf(Cloth.rule, 3));
    paintJacket(canvas, jacket: uniform.jacket, lapel: uniform.lapel);
    canvas.restore();
  }

  @override
  bool shouldRepaint(LogoPainter old) =>
      old.uniform != uniform || old.ground != ground;
}

/// The app icon in [uniform], [size] on each side.
class AppIconPicture extends StatelessWidget {
  const AppIconPicture(this.uniform, {super.key, this.size = 40});

  final Uniform uniform;
  final double size;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
        child: ClipRRect(
          borderRadius: BorderRadius.circular(size * 0.23),
          child: CustomPaint(
            size: Size.square(size),
            painter: LogoPainter(uniform),
          ),
        ),
      );
}

/// The small badge beside "On guard".
class GuardBadge extends StatelessWidget {
  const GuardBadge({super.key, this.size = const Size(14, 17)});

  final Size size;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
        child: CustomPaint(size: size, painter: const _BadgePainter()),
      );
}

class _BadgePainter extends CustomPainter {
  const _BadgePainter();

  @override
  void paint(Canvas canvas, Size size) {
    canvas
      ..save()
      ..scale(size.width / 12.9, size.height / 15.4)
      ..translate(6.45, 7.45);
    paintBadge(canvas, edge: Cloth.ink);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_BadgePainter old) => false;
}

/// A coat button: gold with four holes, or a hollow ring while it can't be
/// used.
class CoatButtonPainter extends CustomPainter {
  const CoatButtonPainter({this.color = Cloth.badge, this.holes, this.ring});

  final Color color;
  final Color? holes;

  /// The ring's colour; null for a real button.
  final Color? ring;

  @override
  void paint(Canvas canvas, Size size) {
    final r = size.width / 2;
    final middle = Offset(r, r);
    if (ring case final ring?) {
      canvas.drawCircle(middle, r - 1.25, strokeOf(ring, 2.5));
      return;
    }
    canvas.drawCircle(middle, r, fillOf(color));
    final out = size.width * 3 / 28;
    for (final (x, y) in const [(-1, -1), (1, -1), (-1, 1), (1, 1)]) {
      canvas.drawCircle(
        middle + Offset(out * x, out * y),
        size.width * 1.7 / 28,
        fillOf(holes ?? Cloth.ink),
      );
    }
  }

  @override
  bool shouldRepaint(CoatButtonPainter old) =>
      old.color != color || old.holes != holes || old.ring != ring;
}

/// The jacket's upper edge across the bottom of a screen: 40 high, lowest in
/// the middle.
class HemPainter extends CustomPainter {
  const HemPainter({required this.jacket, this.lapel, this.ground});

  final Color jacket;

  /// Null while the jacket can't be used: it has no lapels then.
  final Color? lapel;

  /// What shows above the jacket's edge, or nothing.
  final Color? ground;

  static const height = 40.0;

  @override
  void paint(Canvas canvas, Size size) {
    if (ground case final ground?) {
      canvas.drawRect(Offset.zero & Size(size.width, height), fillOf(ground));
    }
    canvas
      ..drawRect(
        Rect.fromLTRB(0, height - 0.5, size.width, size.height),
        fillOf(jacket),
      )
      ..save()
      ..scale(size.width / 360, 1)
      ..drawPath(shape('M0 0 180 24 360 0V41H0z'), fillOf(jacket));
    if (lapel case final lapel?) {
      canvas
        ..drawPath(
          shape('M0 0 180 24 168 36 92 27 104 19 0 12z'),
          fillOf(lapel),
        )
        ..drawPath(
          shape('M360 0 180 24 192 36 268 27 256 19 360 12z'),
          fillOf(lapel),
        );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(HemPainter old) =>
      old.jacket != jacket || old.lapel != lapel || old.ground != ground;
}

/// The top of a sheet of paper: the field shows where its corner is folded.
class CornerPainter extends CustomPainter {
  const CornerPainter({
    required this.field,
    required this.sheet,
    required this.fold,
  });

  /// Null leaves what is behind the corner as it is.
  final Color? field;
  final Color sheet;
  final Color fold;

  static const side = 40.0;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    if (field case final field?) {
      canvas.drawRect(
        Rect.fromLTRB(w - side, 0, w, math.min(side, size.height)),
        fillOf(field),
      );
    }
    canvas
      ..drawPath(
        Path()
          ..lineTo(w - side, 0)
          ..lineTo(w, side)
          ..lineTo(w, size.height)
          ..lineTo(0, size.height)
          ..close(),
        fillOf(sheet),
      )
      ..drawPath(
        Path()
          ..moveTo(w - side, 0)
          ..lineTo(w - side, side)
          ..lineTo(w, side)
          ..close(),
        fillOf(fold),
      );
  }

  @override
  bool shouldRepaint(CornerPainter old) =>
      old.field != field || old.sheet != sheet || old.fold != fold;
}

/// One colour, painted under a sheet's content so that ink shows on it.
class PlainPainter extends CustomPainter {
  const PlainPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) =>
      canvas.drawRect(Offset.zero & size, fillOf(color));

  @override
  bool shouldRepaint(PlainPainter old) => old.color != color;
}

/// The jacket over the whole lock screen, with the badge in its middle.
class LockJacketPainter extends CustomPainter {
  const LockJacketPainter({
    required this.paper,
    required this.jacket,
    required this.lapel,
  });

  final Color paper;
  final Color jacket;
  final Color lapel;

  /// The badge's middle and how much larger than [paintBadge] it is, on a
  /// 360 x 800 screen.
  static const badgeAt = Offset(180, 580);

  @override
  void paint(Canvas canvas, Size size) {
    canvas
      ..drawRect(Offset.zero & size, fillOf(paper))
      ..save()
      ..scale(size.width / 360, size.height / 800);
    for (final (half, edge) in const [
      ('M0 120 180 440V800H0z', 'M0 120 180 440 148 496 44 328 76 288 0 228z'),
      (
        'M360 120 180 440V800H360z',
        'M360 120 180 440 212 496 316 328 284 288 360 228z'
      ),
    ]) {
      canvas
        ..drawPath(shape(half), fillOf(jacket))
        ..drawPath(shape(edge), fillOf(lapel));
    }
    canvas
      ..drawPath(shape('M179 440h2v360h-2z'), fillOf(jacket))
      ..restore()
      ..save()
      ..translate(
        badgeAt.dx / 360 * size.width,
        badgeAt.dy / 800 * size.height,
      )
      ..scale(8);
    paintBadge(canvas);
    canvas.restore();
  }

  @override
  bool shouldRepaint(LockJacketPainter old) =>
      old.paper != paper || old.jacket != jacket || old.lapel != lapel;
}

/// An empty page with a few ruled lines and a folded corner, on the logo's
/// grid: what stands in the jacket before there is a paper.
class BlankPagePainter extends CustomPainter {
  const BlankPagePainter();

  @override
  void paint(Canvas canvas, Size size) {
    canvas
      ..save()
      ..scale(size.width / 56, size.height / 80)
      ..translate(-20, -8)
      ..drawPath(shape(_page), fillOf(Cloth.paper))
      ..drawPath(shape(_pageFold), fillOf(Cloth.paperFold))
      ..drawPath(
        shape('M28 18H52M28 26H68M28 34H68M28 42H60'),
        strokeOf(Cloth.rule, 2),
      )
      ..restore();
  }

  @override
  bool shouldRepaint(BlankPagePainter old) => false;
}
