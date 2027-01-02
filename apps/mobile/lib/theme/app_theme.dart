import 'package:flutter/cupertino.dart' show CupertinoPageTransitionsBuilder;
import 'package:flutter/material.dart';

import 'palette.dart';
import 'tokens.dart';

/// The bundled font (SIL Open Font License, `assets/licenses/`). Fetching
/// fonts at run time would break the offline-only rule.
const fontFamily = 'Schibsted Grotesk';

/// Builds PaperWarden's [ThemeData] from a [Uniform] and a brightness.
///
/// Four text sizes carry everything:
///
/// | Size  | Style                                   | Used for             |
/// | ----- | --------------------------------------- | -------------------- |
/// | 28/34 | `headlineLarge`                         | a sheet's title      |
/// | 20/28 | `titleLarge`                            | bars and headings    |
/// | 16/24 | `bodyLarge`, `bodyMedium`, `titleMedium` | text, names, buttons |
/// | 14/20 | `bodySmall`, `titleSmall`, `labelLarge` | notes, links, labels |
abstract final class AppTheme {
  static ThemeData light([Uniform uniform = Uniform.navy]) =>
      _build(Palette.of(uniform, Brightness.light));

  static ThemeData dark([Uniform uniform = Uniform.navy]) =>
      _build(Palette.of(uniform, Brightness.dark));

  static TextStyle _style(
    double size,
    double line,
    FontWeight weight, [
    double spacing = 0,
  ]) =>
      TextStyle(
        fontFamily: fontFamily,
        fontSize: size,
        height: line / size,
        fontWeight: weight,
        letterSpacing: spacing,
        leadingDistribution: TextLeadingDistribution.even,
      );

  static ThemeData _build(Palette p) {
    final dark = p.brightness == Brightness.dark;
    final body = _style(16, 24, FontWeight.w400);
    final name = _style(16, 24, FontWeight.w600);
    final note = _style(14, 20, FontWeight.w400);
    final link = _style(14, 20, FontWeight.w600);
    final label = _style(14, 20, FontWeight.w700);
    final title = _style(28, 34, FontWeight.w800, -0.42);
    final bar = _style(20, 28, FontWeight.w800, -0.1);
    final textTheme = TextTheme(
      displayLarge: title,
      displayMedium: title,
      // Only the name on the lock screen.
      displaySmall: _style(36, 44, FontWeight.w800, -0.72),
      headlineLarge: title,
      headlineMedium: title,
      headlineSmall: bar,
      titleLarge: bar,
      titleMedium: name,
      titleSmall: link,
      bodyLarge: body,
      bodyMedium: body,
      bodySmall: note,
      labelLarge: label,
      labelMedium: note,
      labelSmall: note,
    ).apply(bodyColor: p.text, displayColor: p.text);

    final scheme = ColorScheme(
      brightness: p.brightness,
      primary: p.fill,
      onPrimary: p.onFill,
      secondary: p.fill,
      onSecondary: p.onFill,
      error: p.danger,
      onError: p.background,
      surface: p.background,
      onSurface: p.text,
      onSurfaceVariant: p.textSecondary,
      surfaceContainerLowest: p.background,
      surfaceContainerLow: p.background,
      surfaceContainer: p.background,
      surfaceContainerHigh: p.background,
      surfaceContainerHighest: p.tint,
      outline: p.outline,
      outlineVariant: p.line,
      surfaceTint: Colors.transparent,
      inverseSurface: p.fill,
      onInverseSurface: p.onFill,
    );

    const square = RoundedRectangleBorder();
    const buttonPadding = EdgeInsets.symmetric(horizontal: Space.lg);
    const buttonSize = Size(tapTarget, tapTarget);

    return ThemeData(
      useMaterial3: true,
      brightness: p.brightness,
      colorScheme: scheme,
      fontFamily: fontFamily,
      scaffoldBackgroundColor: p.background,
      canvasColor: p.background,
      textTheme: textTheme,
      extensions: [p],
      splashFactory: InkSparkle.splashFactory,
      highlightColor: p.text.withValues(alpha: 0.06),
      splashColor: p.text.withValues(alpha: 0.10),
      focusColor: p.text.withValues(alpha: 0.14),
      iconTheme: IconThemeData(color: p.text, size: 24),
      dividerTheme: DividerThemeData(color: p.line, thickness: 1, space: 1),
      appBarTheme: AppBarTheme(
        backgroundColor: p.field,
        foregroundColor: p.onField,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: bar.copyWith(color: p.onField),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          shape: square,
          minimumSize: buttonSize,
          padding: buttonPadding,
          textStyle: name,
          backgroundColor: p.fill,
          foregroundColor: p.onFill,
          disabledBackgroundColor: p.tint,
          disabledForegroundColor: p.textSecondary,
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          shape: square,
          minimumSize: buttonSize,
          padding: buttonPadding,
          textStyle: name,
          foregroundColor: p.text,
          side: BorderSide(color: p.text, width: 1.5),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          shape: square,
          minimumSize: buttonSize,
          padding: const EdgeInsets.symmetric(horizontal: Space.sm),
          textStyle: link,
          foregroundColor: p.text,
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(
          shape: square,
          minimumSize: buttonSize,
        ),
      ),
      inputDecorationTheme: InputDecorationThemeData(
        isDense: true,
        contentPadding: const EdgeInsets.fromLTRB(14, 10, 14, 9),
        constraints: const BoxConstraints(minHeight: 60),
        floatingLabelBehavior: FloatingLabelBehavior.always,
        // A floating label is drawn at three quarters of its size.
        labelStyle: note.copyWith(
          color: p.textSecondary,
          fontSize: 14 / 0.75,
        ),
        floatingLabelStyle: WidgetStateTextStyle.resolveWith(
          (states) => note.copyWith(
            fontSize: 14 / 0.75,
            color:
                states.contains(WidgetState.error) ? p.danger : p.textSecondary,
          ),
        ),
        hintStyle: body.copyWith(color: p.textSecondary),
        helperStyle: note.copyWith(color: p.textSecondary),
        helperMaxLines: 6,
        errorStyle: link.copyWith(color: p.danger),
        errorMaxLines: 6,
        border: BoxBorderSide(BorderSide(color: p.outline)),
        enabledBorder: BoxBorderSide(BorderSide(color: p.outline)),
        disabledBorder: BoxBorderSide(BorderSide(color: p.line)),
        focusedBorder: BoxBorderSide(BorderSide(color: p.text, width: 3)),
        errorBorder: BoxBorderSide(BorderSide(color: p.danger, width: 3)),
        focusedErrorBorder:
            BoxBorderSide(BorderSide(color: p.danger, width: 3)),
      ),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: p.text,
        selectionHandleColor: dark ? p.textSecondary : p.text,
        selectionColor:
            (dark ? p.textSecondary : Cloth.badge).withValues(alpha: 0.4),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.fixed,
        backgroundColor: p.fill,
        contentTextStyle: note.copyWith(color: p.onFill),
        actionTextColor: p.onFill,
        shape: square,
        elevation: 0,
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: p.background,
        surfaceTintColor: Colors.transparent,
        shape: square,
        titleTextStyle: bar.copyWith(color: p.text),
        contentTextStyle: body.copyWith(color: p.text),
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        modalBarrierColor: Color(0xA60B1220),
        elevation: 0,
        shape: square,
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: p.background,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          side: BorderSide(color: p.outline),
          borderRadius: BorderRadius.zero,
        ),
        textStyle: body.copyWith(color: p.text),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: p.text,
        linearTrackColor: p.line,
      ),
      sliderTheme: SliderThemeData(
        trackHeight: 2,
        activeTrackColor: p.onField,
        inactiveTrackColor: p.onField,
        thumbColor: p.onField,
        overlayColor: p.onField.withValues(alpha: 0.12),
        thumbShape: const _BarThumb(),
        trackShape: const RectangularSliderTrackShape(),
      ),
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {
          TargetPlatform.android: _PaperTransition(),
          TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
          TargetPlatform.macOS: CupertinoPageTransitionsBuilder(),
          TargetPlatform.windows: _PaperTransition(),
          TargetPlatform.linux: _PaperTransition(),
        },
      ),
    );
  }
}

/// The edge of a box on a printed form: a plain rectangle with the label
/// inside it. Boxes placed under each other share an edge with [joined].
class BoxBorderSide extends InputBorder {
  const BoxBorderSide(BorderSide side, {this.joined = false})
      : super(borderSide: side);

  /// Leaves the top edge to the box above.
  final bool joined;

  @override
  bool get isOutline => false;

  @override
  EdgeInsetsGeometry get dimensions => EdgeInsets.zero;

  @override
  BoxBorderSide copyWith({BorderSide? borderSide}) =>
      BoxBorderSide(borderSide ?? this.borderSide, joined: joined);

  @override
  ShapeBorder scale(double t) =>
      BoxBorderSide(borderSide.scale(t), joined: joined);

  @override
  Path getInnerPath(Rect rect, {TextDirection? textDirection}) =>
      Path()..addRect(rect.deflate(borderSide.width));

  @override
  Path getOuterPath(Rect rect, {TextDirection? textDirection}) =>
      Path()..addRect(rect);

  @override
  void paint(
    Canvas canvas,
    Rect rect, {
    double? gapStart,
    double gapExtent = 0,
    double gapPercentage = 0,
    TextDirection? textDirection,
  }) {
    final paint = borderSide.toPaint();
    final r = rect.deflate(borderSide.width / 2);
    if (!joined) {
      canvas.drawRect(r, paint);
      return;
    }
    canvas.drawPath(
      Path()
        ..moveTo(r.left, rect.top)
        ..lineTo(r.left, r.bottom)
        ..lineTo(r.right, r.bottom)
        ..lineTo(r.right, rect.top),
      paint,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is BoxBorderSide &&
      other.borderSide == borderSide &&
      other.joined == joined;

  @override
  int get hashCode => Object.hash(borderSide, joined);
}

/// An upright bar to drag.
class _BarThumb extends SliderComponentShape {
  const _BarThumb();

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) => const Size(12, 28);

  @override
  void paint(
    PaintingContext context,
    Offset center, {
    required Animation<double> activationAnimation,
    required Animation<double> enableAnimation,
    required bool isDiscrete,
    required TextPainter labelPainter,
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required TextDirection textDirection,
    required double value,
    required double textScaleFactor,
    required Size sizeWithOverflow,
  }) {
    context.canvas.drawRect(
      Rect.fromCenter(center: center, width: 12, height: 28),
      Paint()..color = sliderTheme.thumbColor!,
    );
  }
}

/// A new sheet is laid on the last one: it comes up a little as it appears.
class _PaperTransition extends PageTransitionsBuilder {
  const _PaperTransition();

  @override
  Duration get transitionDuration => const Duration(milliseconds: 300);

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 200);

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    final eased = CurvedAnimation(
      parent: animation,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    // Solid, as paper is: what is under it never shows through.
    return SlideTransition(
      position:
          Tween(begin: const Offset(0, 1), end: Offset.zero).animate(eased),
      child: child,
    );
  }
}
