import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/app.dart';
import 'package:paperwarden/app_info.dart';
import 'package:paperwarden/screens/privacy_policy_screen.dart';
import 'package:paperwarden/screens/settings_screen.dart';
import 'package:paperwarden/settings/app_storage.dart';
import 'package:paperwarden/settings/picture_format.dart';
import 'package:paperwarden/settings/settings_backend.dart';
import 'package:paperwarden/widgets/grouped_list.dart';

Future<void> _openSettings(
  WidgetTester tester, [
  List<Override> overrides = const [],
]) async {
  await tester.pumpWidget(
    ProviderScope(overrides: overrides, child: const PaperWardenApp()),
  );
  await tester.tap(find.descendant(
    of: find.byType(NavigationBar),
    matching: find.text('Settings'),
  ));
  await tester.pumpAndSettle();
}

Finder _inSettings(Finder finder) =>
    find.descendant(of: find.byType(SettingsScreen), matching: finder);

/// Scrolls the lazily built Settings list until the row exists and shows.
Future<Finder> _reveal(WidgetTester tester, String title) async {
  final row = _inSettings(find.widgetWithText(ListRow, title));
  await tester.scrollUntilVisible(
    row,
    200,
    scrollable: _inSettings(find.byType(Scrollable)).first,
  );
  await tester.pumpAndSettle();
  return row;
}

Future<void> _tapRow(WidgetTester tester, String title) async {
  final row = await _reveal(tester, title);
  await tester.tap(row);
  await tester.pumpAndSettle();
}

Brightness _brightness(WidgetTester tester) =>
    Theme.of(tester.element(find.byType(SettingsScreen))).brightness;

void main() {
  testWidgets('states that documents are processed locally', (tester) async {
    await _openSettings(tester);

    expect(find.text('Local-only processing'), findsOneWidget);
    expect(
      find.text('PaperWarden does not upload your documents.'),
      findsOneWidget,
    );
  });

  testWidgets('the theme choice applies immediately', (tester) async {
    await _openSettings(tester);
    expect(_brightness(tester), Brightness.light);

    await _tapRow(tester, 'Theme');
    await tester.tap(find.text('Dark'));
    await tester.pumpAndSettle();

    expect(_brightness(tester), Brightness.dark);
    expect(_inSettings(find.text('Dark')), findsOneWidget);

    await _tapRow(tester, 'Theme');
    await tester.tap(find.text('System'));
    await tester.pumpAndSettle();

    expect(_brightness(tester), Brightness.light);
    expect(_inSettings(find.text('System')), findsOneWidget);
  });

  test('the shown version matches pubspec.yaml', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final declared = RegExp(r'^version:\s*([^+\s]+)', multiLine: true)
        .firstMatch(pubspec)
        ?.group(1);

    expect(appVersion, declared);
  });

  testWidgets('shows the app version', (tester) async {
    await _openSettings(tester);
    final row = await _reveal(tester, 'Version');

    expect(tester.widget<ListRow>(row).value, appVersion);
  });

  test('the bundled privacy policy matches PRIVACY.md', () {
    final bundled = File(PrivacyPolicyScreen.asset).readAsStringSync();
    final source = File('../../PRIVACY.md').readAsStringSync();

    expect(bundled, source);
  });

  testWidgets('opens the privacy policy offline', (tester) async {
    await _openSettings(tester);

    await _tapRow(tester, 'Privacy policy');

    expect(find.byType(PrivacyPolicyScreen), findsOneWidget);
    expect(find.text('Commitments'), findsOneWidget);
    expect(
      find.textContaining('Documents and derived content are processed'),
      findsOneWidget,
    );
  });

  testWidgets('nothing in Settings is coming soon', (tester) async {
    await _openSettings(tester);
    for (final title in [
      'App Lock',
      'Default picture format',
      'Storage used',
      'Clear cache',
      'Version',
    ]) {
      final row = await _reveal(tester, title);
      expect(tester.widget<ListRow>(row).comingSoon, isFalse, reason: title);
    }
    expect(find.text('Coming soon'), findsNothing);
  });

  testWidgets('the default picture format is kept', (tester) async {
    final settings = MemorySettings();
    await _openSettings(tester, [settingsProvider.overrideWithValue(settings)]);
    await _tapRow(tester, 'Default picture format');
    await tester.tap(find.text('JPEG'));
    await tester.pumpAndSettle();
    expect(settings.values[pictureFormatKey], 'jpeg');
    expect(_inSettings(find.text('JPEG')), findsOneWidget);
  });

  testWidgets('storage is shown, and clearing removes temporary files',
      (tester) async {
    final storage = _FakeStorage();
    await _openSettings(
        tester, [appStorageProvider.overrideWithValue(storage)]);
    await _reveal(tester, 'Clear cache');
    expect(_inSettings(find.text('3 KB')), findsOneWidget);
    expect(_inSettings(find.text('2 KB')), findsOneWidget);

    await _tapRow(tester, 'Clear cache');
    expect(find.text('Temporary files removed'), findsOneWidget);
    expect(storage.temporary, 0);
    expect(_inSettings(find.text('1 KB')), findsOneWidget);
  });

  test('stored sizes count every file once and follow no links', () async {
    final dir = await Directory.systemTemp.createTemp('storage-test');
    addTearDown(() => dir.delete(recursive: true));
    await File('${dir.path}/a').writeAsBytes(List.filled(100, 0));
    await Directory('${dir.path}/sub').create();
    await File('${dir.path}/sub/b').writeAsBytes(List.filled(50, 0));
    expect(await sizeOf(dir.path), 150);
    expect(await sizeOf('${dir.path}/none'), 0);
    expect(await sizeOf(null), 0);
  });
}

class _FakeStorage implements AppStorage {
  int temporary = 2048;

  @override
  Future<StorageUse> used() async =>
      StorageUse(data: 1024, temporary: temporary);

  @override
  Future<void> clearTemporary() async => temporary = 0;
}
