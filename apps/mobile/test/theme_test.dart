import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/theme/app_theme.dart';
import 'package:paperwarden/theme/palette.dart';

/// WCAG 2.x contrast ratio between two opaque colors.
double contrast(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  final lighter = la > lb ? la : lb;
  final darker = la > lb ? lb : la;
  return (lighter + 0.05) / (darker + 0.05);
}

/// WCAG AA for text, and for the edges of controls.
const _text = 4.5;
const _edge = 3.0;

void main() {
  for (final uniform in Uniform.values) {
    for (final brightness in Brightness.values) {
      final p = Palette.of(uniform, brightness);
      group('${uniform.name}, ${brightness.name}', () {
        test('every text meets WCAG AA on what it stands on', () {
          for (final (name, ink, ground) in [
            ('text on paper', p.text, p.background),
            ('quiet text on paper', p.textSecondary, p.background),
            ('quiet text on a key that is off', p.textSecondary, p.tint),
            ('mistakes on paper', p.danger, p.background),
            ('text on the field', p.onField, p.field),
            ('text on a folder tab', p.text, p.tab),
            ('text on a filled button', p.onFill, p.fill),
            ('words on the jacket', Colors.white, p.jacket),
            ('words on the strip of cloth', Colors.white, uniform.jacket),
            ('ink on the badge', Cloth.ink, Cloth.badge),
            ('ink on a page', Cloth.ink, Cloth.paper),
            ('ink on the lock paper', Cloth.ink, p.lockPaper),
          ]) {
            expect(
              contrast(ink, ground),
              greaterThanOrEqualTo(_text),
              reason: name,
            );
          }
        });

        test('what can be pressed or is chosen can be told apart', () {
          for (final (name, mark, ground) in [
            ('the edge of a field or tick box', p.outline, p.background),
            ('a filled button on paper', p.fill, p.background),
            ('the badge on the jacket', Cloth.badge, p.jacket),
            ('the tick on a strip', uniform.jacket, uniform.field),
          ]) {
            expect(
              contrast(mark, ground),
              greaterThanOrEqualTo(_edge),
              reason: name,
            );
          }
        });
      });
    }
  }

  test('themes carry their uniform and brightness', () {
    for (final uniform in Uniform.values) {
      for (final (theme, brightness) in [
        (AppTheme.light(uniform), Brightness.light),
        (AppTheme.dark(uniform), Brightness.dark),
      ]) {
        final palette = theme.extension<Palette>()!;
        expect(theme.brightness, brightness);
        expect(palette.brightness, brightness);
        expect(palette.field, Palette.of(uniform, brightness).field);
      }
    }
  });
}
