import 'package:flutter/material.dart';

import '../theme/palette.dart';
import 'shapes.dart';

/// What a tool does, shown on the page it does it to.
enum ToolDrawing {
  blackOut,
  hiddenDetails,
  password,
  securityCheck,
  scan,
  imagesToPdf,
  convert,
  readText,
  organize,
  merge,
  extract,
  rotate,
  fillInForm,
  sign,
  compress,
  repair;

  /// The drawing, [width] wide and a fifth higher. Large ones get finer
  /// lines.
  Widget picture({double width = 30}) => ExcludeSemantics(
        child: Builder(
          builder: (context) => CustomPaint(
            size: Size(width, width * 1.2),
            painter: _ToolPainter(
              this,
              context.palette.text,
              large: width > 99,
            ),
          ),
        ),
      );
}

/// Draws on a 40 x 48 grid. Lines on the page are always dark; lines beside
/// it take the text colour, so they show at night too.
class _ToolPainter extends CustomPainter {
  const _ToolPainter(this.tool, this.outside, {required this.large});

  final ToolDrawing tool;
  final Color outside;
  final bool large;

  double get _line => large ? 0.9 : 2;
  double get _dash => large ? 1.5 : 3;

  @override
  void paint(Canvas canvas, Size size) {
    const ink = Cloth.ink;
    const gold = Cloth.badge;
    const white = Cloth.paper;
    canvas
      ..save()
      ..scale(size.width / 40, size.height / 48);

    void fill(String d, [Color color = ink]) =>
        canvas.drawPath(shape(d), fillOf(color));
    void line(String d, [double? width, Color color = ink]) =>
        canvas.drawPath(shape(d), strokeOf(color, width ?? _line));
    void box(double x, double y, double w, double h, [Color color = white]) {
      final r = Rect.fromLTWH(x, y, w, h);
      canvas
        ..drawRect(r, fillOf(color))
        ..drawRect(r, strokeOf(ink, _line));
    }

    void dashes(double x, double y, double w, double h,
        {Color color = ink, Color? inside}) {
      final r = Rect.fromLTWH(x, y, w, h);
      if (inside != null) canvas.drawRect(r, fillOf(inside));
      canvas.drawPath(
        dashed(Path()..addRect(r), _dash),
        strokeOf(color, _line),
      );
    }

    void page() {
      const d = 'M4 3H26L35 12V45H4z';
      fill(d, white);
      line(d);
      line('M26 3V12H35');
    }

    void writing(List<int> rows) => line(
          [for (final y in rows) 'M9 ${y}H${y < 14 ? 21 : 30}'].join(),
          null,
          Cloth.inkQuiet,
        );

    switch (tool) {
      case ToolDrawing.blackOut:
        page();
        writing([11, 35]);
        line('M9 19H30M9 27H22', 5);
      case ToolDrawing.hiddenDetails:
        page();
        writing([11, 18]);
        dashes(9, 26, 21, 13, inside: gold);
      case ToolDrawing.password:
        page();
        canvas.drawCircle(const Offset(19.5, 24), 4.5, fillOf(ink));
        fill('M17.5 26h4l2 11h-8z');
      case ToolDrawing.securityCheck:
        page();
        writing([11]);
        line('M25 33l10 11', 4);
        canvas
          ..drawCircle(const Offset(19, 26), 8.5, fillOf(gold))
          ..drawCircle(const Offset(19, 26), 8.5, strokeOf(ink, _line));
      case ToolDrawing.scan:
        box(9, 9, 22, 30);
        line('M2 11V2H11M29 2H38V11M38 37V46H29M11 46H2V37', 3.5, gold);
        line('M14 17H26M14 24H26M14 31H21', null, Cloth.inkQuiet);
      case ToolDrawing.imagesToPdf:
        page();
        fill('M8 40l9-14 6 8 3-4 6 10z');
        canvas.drawCircle(const Offset(13, 17), 4, fillOf(gold));
      case ToolDrawing.convert:
        page();
        writing([11, 18]);
        fill('M4 45 35 22V45z', gold);
        line('M4 45 35 22V45z');
      case ToolDrawing.readText:
        page();
        line('M10 19H29M19.5 19V38', 5);
      case ToolDrawing.organize:
        box(2, 14, 14, 22);
        box(24, 14, 14, 22);
        box(13, 4, 14, 22, gold);
        line(
          'M8 43H32M8 43l4-3.5M8 43l4 3.5M32 43l-4-3.5M32 43l-4 3.5',
          null,
          outside,
        );
      case ToolDrawing.merge:
        box(3, 3, 21, 28);
        box(16, 17, 21, 28);
        box(16, 17, 8, 14, gold);
      case ToolDrawing.extract:
        dashes(3, 16, 22, 29, color: outside);
        box(15, 3, 22, 29, gold);
      case ToolDrawing.rotate:
        box(2, 20, 36, 25);
        line(
          'M8 13C14 4 26 4 32 12M32 12l1-8M32 12l-8-1',
          null,
          outside,
        );
        line('M8 27V38M14 27V38', null, Cloth.inkQuiet);
      case ToolDrawing.fillInForm:
        page();
        writing([11]);
        box(9, 18, 21, 8, gold);
        box(9, 31, 21, 8);
      case ToolDrawing.sign:
        page();
        writing([11, 18]);
        line('M8 38H31', null, Cloth.inkQuiet);
        line('M9 33c4-11 8-11 6-4s4 4 6 0 3-1 8 0', large ? 1.4 : 2.5);
      case ToolDrawing.compress:
        dashes(3, 3, 34, 42, color: outside);
        box(3, 21, 18, 24, gold);
      case ToolDrawing.repair:
        page();
        line('M4 27l7-4 7 6 8-6 9 4');
        fill('M15 15l9-2 3 24-9 2z', gold);
        line('M15 15l9-2 3 24-9 2z');
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_ToolPainter old) =>
      old.tool != tool || old.outside != outside || old.large != large;
}
