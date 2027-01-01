import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/app.dart';
import 'package:paperwarden/screens/papers_screen.dart';
import 'package:paperwarden/screens/scan_screen.dart';
import 'package:paperwarden/screens/settings_screen.dart';
import 'package:paperwarden/screens/tools_screen.dart';

import 'jacket_helpers.dart';

void main() {
  Future<void> start(WidgetTester tester) =>
      tester.pumpWidget(const ProviderScope(child: PaperWardenApp()));

  testWidgets('opens on Papers, with Scan and Tools beside it', (tester) async {
    await start(tester);
    for (final label in ['Papers', 'Scan', 'Tools']) {
      expect(tabNamed(label), findsOneWidget, reason: label);
    }
    expect(find.byType(PapersScreen), findsOneWidget);
    expect(find.byType(ToolsScreen), findsNothing);
  });

  testWidgets('each place shows its screen and says which is open',
      (tester) async {
    await start(tester);
    for (final (label, screen) in [
      ('Tools', ToolsScreen),
      ('Papers', PapersScreen),
    ]) {
      await openTab(tester, label);
      expect(find.byType(screen), findsOneWidget, reason: label);
      for (final tab in ['Papers', 'Tools']) {
        expect(
          tester.getSemantics(tabNamed(tab)),
          isSemantics(isButton: true, isSelected: tab == label),
          reason: tab,
        );
      }
    }
  });

  testWidgets('the badge opens the scanner', (tester) async {
    await start(tester);
    await openTab(tester, 'Scan');
    expect(find.byType(ScanScreen), findsOneWidget);
    await goBack(tester);
    expect(find.byType(PapersScreen), findsOneWidget);
  });

  testWidgets('places keep their state when switching', (tester) async {
    await start(tester);
    final before = tester.element(find.byType(PapersScreen));
    await openTab(tester, 'Tools');
    await openTab(tester, 'Papers');
    expect(
      identical(tester.element(find.byType(PapersScreen)), before),
      isTrue,
    );
  });

  testWidgets('Back goes from Tools to Papers first', (tester) async {
    await start(tester);
    await openTab(tester, 'Tools');
    await goBack(tester);
    expect(find.byType(PapersScreen), findsOneWidget);
  });

  testWidgets('the gear opens Settings from both places', (tester) async {
    await start(tester);
    for (final label in ['Papers', 'Tools']) {
      await openTab(tester, label);
      await openSettings(tester);
      expect(find.byType(SettingsScreen), findsOneWidget);
      await goBack(tester);
      expect(find.byType(SettingsScreen), findsNothing);
    }
  });

  testWidgets('follows the system dark theme', (tester) async {
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    await start(tester);
    final context = tester.element(find.byType(PapersScreen));
    expect(Theme.of(context).brightness, Brightness.dark);
  });

  testWidgets('shows the on-device promise', (tester) async {
    await start(tester);
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Everything stays on this phone'),
      findsOneWidget,
    );
  });

  for (final brightness in Brightness.values) {
    testWidgets('both places meet contrast and tap targets, ${brightness.name}',
        (tester) async {
      tester.platformDispatcher.platformBrightnessTestValue = brightness;
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      await start(tester);
      for (final label in ['Papers', 'Tools']) {
        await openTab(tester, label);
        await expectLater(tester, meetsGuideline(textContrastGuideline));
        await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
        await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
      }
    });
  }

  for (final scale in [1.3, 2.0]) {
    testWidgets('nothing overflows on a small phone at $scale times the text',
        (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await start(tester);
      await tester.pumpAndSettle();
      await openTab(tester, 'Tools');
      await openSettings(tester);
      await tester.drag(find.byType(Scrollable).first, const Offset(0, -2000));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }
}
