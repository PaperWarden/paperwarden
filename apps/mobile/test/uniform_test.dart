import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/app.dart';
import 'package:paperwarden/screens/papers_screen.dart';
import 'package:paperwarden/screens/settings_screen.dart';
import 'package:paperwarden/screens/uniform_screen.dart';
import 'package:paperwarden/settings/settings_backend.dart';
import 'package:paperwarden/theme/palette.dart';
import 'package:paperwarden/theme/uniform_provider.dart';

import 'jacket_helpers.dart';

void main() {
  late List<String> icons;

  setUp(() {
    icons = [];
    TestWidgetsFlutterBinding.ensureInitialized()
        .defaultBinaryMessenger
        .setMockMethodCallHandler(appIconChannel, (call) async {
      expect(call.method, 'set');
      icons.add(call.arguments as String);
      return null;
    });
  });
  tearDown(
    () => TestWidgetsFlutterBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(appIconChannel, null),
  );

  Future<MemorySettings> start(
    WidgetTester tester, [
    Map<String, String>? values,
  ]) async {
    final settings = MemorySettings({...?values});
    await tester.pumpWidget(ProviderScope(
      overrides: [settingsProvider.overrideWithValue(settings)],
      child: const PaperWardenApp(),
    ));
    await tester.pumpAndSettle();
    return settings;
  }

  Color field(WidgetTester tester, Type screen) =>
      tester.element(find.byType(screen)).palette.field;

  testWidgets('navy until one is chosen, also for one it does not know',
      (tester) async {
    await start(tester, {uniformKey: 'tartan'});
    expect(field(tester, PapersScreen), Uniform.navy.field);
    expect(icons, ['navy']);
  });

  testWidgets('the one chosen before is worn, and so is its icon',
      (tester) async {
    await start(tester, {uniformKey: 'copper'});
    expect(field(tester, PapersScreen), Uniform.copper.field);
    expect(icons, ['copper']);
  });

  testWidgets('a tap only tries it on; Use changes the app and its icon',
      (tester) async {
    final settings = await start(tester);
    await openSettings(tester);
    await tester.tap(find.text('Navy'));
    await tester.pumpAndSettle();

    final strips = find.byWidgetPredicate(
      (widget) => widget is Semantics && widget.properties.checked == true,
    );
    expect(
      find.descendant(of: strips, matching: find.text('Navy')),
      findsOneWidget,
    );
    await revealAndTap(tester, find.text('Forest'));
    expect(
      find.descendant(of: strips, matching: find.text('Forest')),
      findsOneWidget,
    );
    expect(settings.values[uniformKey], isNull);
    expect(icons, ['navy']);

    await press(tester, 'Use this uniform');
    expect(find.byType(UniformScreen), findsNothing);
    expect(field(tester, SettingsScreen), Uniform.forest.field);
    expect(settings.values[uniformKey], 'forest');
    expect(icons, ['navy', 'forest']);
  });

  testWidgets('a second tap on Use closes nothing else', (tester) async {
    await start(tester);
    await openSettings(tester);
    await tester.tap(find.text('Navy'));
    await tester.pumpAndSettle();
    await revealAndTap(tester, find.text('Forest'));

    // iOS asks about the icon, which takes a while.
    final asked = Completer<void>();
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(appIconChannel, (_) => asked.future);
    await tester.tap(actionButton('Use this uniform'));
    await tester.pump();
    await tester.tap(actionButton('Use this uniform'));
    await tester.pump();
    asked.complete();
    await tester.pumpAndSettle();
    expect(find.byType(UniformScreen), findsNothing);
    expect(find.byType(SettingsScreen), findsOneWidget);
  });

  testWidgets('leaving without Use changes nothing', (tester) async {
    final settings = await start(tester);
    await openSettings(tester);
    await tester.tap(find.text('Navy'));
    await tester.pumpAndSettle();
    await revealAndTap(tester, find.text('Khaki'));
    await goBack(tester);
    expect(field(tester, SettingsScreen), Uniform.navy.field);
    expect(settings.values, isEmpty);
    expect(icons, ['navy']);
  });

  testWidgets('without an icon to change the colours still do', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      appIconChannel,
      (_) async => throw PlatformException(code: 'none'),
    );
    await start(tester, {uniformKey: 'burgundy'});
    expect(field(tester, PapersScreen), Uniform.burgundy.field);
    expect(tester.takeException(), isNull);
  });
}
