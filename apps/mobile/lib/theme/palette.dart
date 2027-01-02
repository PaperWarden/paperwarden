import 'package:flutter/material.dart';

/// The six cloths a user can dress PaperWarden in. Each is three colours: the
/// [field] papers lie on, the [jacket] and its [lapel].
enum Uniform {
  navy('Navy', Color(0xFF8DB4EE), Color(0xFF14233C), Color(0xFF2B4773)),
  khaki('Khaki', Color(0xFFDCC68E), Color(0xFF473C20), Color(0xFF74663A)),
  forest('Forest', Color(0xFF9CCFAD), Color(0xFF12322A), Color(0xFF28594A)),
  burgundy('Burgundy', Color(0xFFF0A9A9), Color(0xFF4B1122), Color(0xFF7F2740)),
  charcoal('Charcoal', Color(0xFFC5C9CF), Color(0xFF181A1E), Color(0xFF41454D)),
  copper('Copper', Color(0xFFFFB574), Color(0xFF40200D), Color(0xFF743E1A));

  const Uniform(this.label, this.field, this.jacket, this.lapel);

  final String label;
  final Color field;
  final Color jacket;
  final Color lapel;
}

/// The colours that are the same in every uniform.
abstract final class Cloth {
  /// The badge and the coat buttons.
  static const badge = Color(0xFFF2B92F);

  /// Ink on white paper and on the badge, whatever the uniform.
  static const ink = Color(0xFF14233C);

  /// The quieter lines in a drawing of a page.
  static const inkQuiet = Color(0xFF64748C);

  /// The ruled lines of a page that is not shown.
  static const rule = Color(0xFF9AA9BF);

  static const paper = Color(0xFFFFFFFF);
  static const paperFold = Color(0xFFC8D2E1);

  /// What a signature is drawn on.
  static const pad = Color(0xFFE9EDF3);
}

/// Colour roles for one uniform and one brightness.
///
/// Every text/background pair is checked against WCAG AA in
/// `test/theme_test.dart`, in all six uniforms, so a change that hurts
/// legibility fails CI.
@immutable
class Palette extends ThemeExtension<Palette> {
  const Palette({
    required this.brightness,
    required this.field,
    required this.onField,
    required this.jacket,
    required this.lapel,
    required this.background,
    required this.text,
    required this.textSecondary,
    required this.line,
    required this.outline,
    required this.tint,
    required this.fill,
    required this.onFill,
    required this.danger,
    required this.fold,
    required this.lockPaper,
  });

  factory Palette.of(Uniform uniform, Brightness brightness) {
    if (brightness == Brightness.light) {
      return Palette(
        brightness: brightness,
        field: uniform.field,
        onField: uniform.jacket,
        jacket: uniform.jacket,
        lapel: uniform.lapel,
        background: const Color(0xFFFFFFFF),
        text: uniform.jacket,
        textSecondary: const Color(0xFF505A6B),
        line: const Color(0xFFCBD2DC),
        outline: const Color(0xFF6F7A8B),
        tint: const Color(0xFFE9EDF3),
        fill: uniform.jacket,
        onFill: const Color(0xFFFFFFFF),
        danger: const Color(0xFFB3261E),
        fold: const Color(0xFFC8D2E1),
        lockPaper: const Color(0xFFFFFFFF),
      );
    }
    return Palette(
      brightness: brightness,
      field: uniform.jacket,
      onField: const Color(0xFFFFFFFF),
      // At night the field is the jacket's own colour, so the jacket takes
      // the lapel's and the lapel a lighter one, to stay visible on it.
      jacket: uniform.lapel,
      lapel: Color.lerp(uniform.field, uniform.lapel, 0.55)!,
      background: const Color(0xFF0F131A),
      text: const Color(0xFFFFFFFF),
      textSecondary: const Color(0xFFB6BFCC),
      line: const Color(0xFF343C49),
      outline: const Color(0xFF8B95A5),
      tint: const Color(0xFF232A36),
      fill: const Color(0xFFFFFFFF),
      onFill: uniform.jacket,
      danger: const Color(0xFFFF9A90),
      fold: const Color(0xFF3B4658),
      lockPaper: const Color(0xFFC3CFE2),
    );
  }

  final Brightness brightness;

  /// What papers lie on, and the strip around a sheet's folded corner.
  final Color field;

  /// Text and icons on [field].
  final Color onField;

  /// The jacket. Text on it is always white.
  final Color jacket;
  final Color lapel;

  /// A sheet of paper, as the screen.
  final Color background;
  final Color text;

  /// Supporting text, such as sizes and dates.
  final Color textSecondary;

  /// Thin lines between rows.
  final Color line;

  /// The edge of anything that can be filled in or chosen.
  final Color outline;

  /// A jacket or key that can't be used yet.
  final Color tint;

  /// Filled buttons and chosen things.
  final Color fill;
  final Color onFill;

  /// Mistakes and failures, as text or edge.
  final Color danger;

  /// The back of a sheet's folded corner.
  final Color fold;

  /// The paper in the jacket on the lock screen.
  final Color lockPaper;

  /// An unselected folder tab.
  Color get tab => Color.lerp(background, field, 0.62)!;

  @override
  Palette copyWith() => this;

  @override
  Palette lerp(Palette? other, double t) {
    if (other == null) return this;
    Color mix(Color a, Color b) => Color.lerp(a, b, t) ?? b;
    return Palette(
      brightness: t < 0.5 ? brightness : other.brightness,
      field: mix(field, other.field),
      onField: mix(onField, other.onField),
      jacket: mix(jacket, other.jacket),
      lapel: mix(lapel, other.lapel),
      background: mix(background, other.background),
      text: mix(text, other.text),
      textSecondary: mix(textSecondary, other.textSecondary),
      line: mix(line, other.line),
      outline: mix(outline, other.outline),
      tint: mix(tint, other.tint),
      fill: mix(fill, other.fill),
      onFill: mix(onFill, other.onFill),
      danger: mix(danger, other.danger),
      fold: mix(fold, other.fold),
      lockPaper: mix(lockPaper, other.lockPaper),
    );
  }
}

/// Reads the active [Palette] from the theme.
extension PaletteContext on BuildContext {
  Palette get palette =>
      Theme.of(this).extension<Palette>() ??
      Palette.of(Uniform.navy, Theme.of(this).brightness);
}
