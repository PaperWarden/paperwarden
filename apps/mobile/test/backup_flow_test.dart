import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/app.dart';
import 'package:paperwarden/screens/settings_screen.dart';
import 'package:paperwarden/settings/backup_flow.dart';
import 'package:paperwarden/settings/settings_backend.dart';
import 'package:paperwarden/theme/theme_mode_provider.dart';
import 'package:paperwarden/widgets/paper.dart';
import 'package:paperwarden/theme/palette.dart';
import 'package:paperwarden/theme/uniform_provider.dart';

import 'jacket_helpers.dart';

/// Settings in memory that also export and import, like the core does.
class FakeSettings extends MemorySettings {
  FakeSettings([super.values]);

  BackupPreviewResult preview = const BackupPreviewResult();
  Map<String, String> toApply = const {};
  Uint8List? previewed;
  int applied = 0;

  @override
  Future<Uint8List> exportBackup() async =>
      Uint8List.fromList(utf8.encode(jsonEncode(values)));

  @override
  Future<BackupPreviewResult> previewBackup(Uint8List bytes) async {
    previewed = bytes;
    return preview;
  }

  @override
  Future<int> applyBackup() async {
    applied++;
    values.addAll(toApply);
    return toApply.length;
  }
}

class FakeFiles implements BackupFiles {
  FakeFiles({this.saveAnswer = true, this.openAnswer, this.openError});

  final bool saveAnswer;
  final Uint8List? openAnswer;
  final PlatformException? openError;
  Uint8List? saved;

  @override
  Future<bool> save(Uint8List bytes) async {
    saved = bytes;
    return saveAnswer;
  }

  @override
  Future<Uint8List?> open() async {
    final error = openError;
    if (error != null) throw error;
    return openAnswer;
  }
}

Future<void> showSettings(
  WidgetTester tester,
  SettingsBackend settings, {
  BackupFiles files = const BackupFiles(),
}) async {
  await tester.pumpWidget(ProviderScope(
    overrides: [
      settingsProvider.overrideWithValue(settings),
      backupFilesProvider.overrideWithValue(files),
    ],
    child: const PaperWardenApp(),
  ));
  await openSettings(tester);
}

/// Taps one of the links beside "Settings backup".
Future<void> tapLink(WidgetTester tester, String label) =>
    revealAndTap(tester, find.widgetWithText(LinkButton, label));

Brightness brightness(WidgetTester tester) =>
    Theme.of(tester.element(find.byType(SettingsScreen))).brightness;

BackupChange change(
  BackupChangeKind kind,
  String name, {
  String? from,
  String? to,
}) =>
    BackupChange(kind: kind, name: name, from: from, to: to);

void main() {
  group('theme', () {
    testWidgets('a stored theme applies at launch', (tester) async {
      await showSettings(tester, FakeSettings({themeKey: 'dark'}));
      expect(brightness(tester), Brightness.dark);
    });

    testWidgets('choosing a theme stores it', (tester) async {
      final settings = FakeSettings();
      await showSettings(tester, settings);

      await revealAndTap(tester, find.text('Theme'));
      await tester.tap(find.text('Dark'));
      await tester.pumpAndSettle();

      expect(brightness(tester), Brightness.dark);
      expect(settings.values[themeKey], 'dark');
    });

    testWidgets('an unknown stored value follows the system', (tester) async {
      await showSettings(tester, FakeSettings({themeKey: 'purple'}));
      expect(brightness(tester), Brightness.light);
    });
  });

  group('export', () {
    testWidgets('the exported file goes where the user picks', (tester) async {
      final settings = FakeSettings({themeKey: 'dark'});
      final files = FakeFiles();
      await showSettings(tester, settings, files: files);

      await tapLink(tester, 'Save');

      expect(utf8.decode(files.saved!), contains('dark'));
      expect(find.text(exportedMessage), findsOneWidget);
    });

    testWidgets('cancelling the save says nothing', (tester) async {
      final files = FakeFiles(saveAnswer: false);
      await showSettings(tester, FakeSettings(), files: files);

      await tapLink(tester, 'Save');

      expect(files.saved, isNotNull);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('without a database there is nothing to export',
        (tester) async {
      final files = FakeFiles();
      await showSettings(tester, MemorySettings(), files: files);

      await tapLink(tester, 'Save');

      expect(files.saved, isNull);
      expect(find.text(notStoredMessage), findsOneWidget);
    });
  });

  group('import', () {
    final file = Uint8List.fromList(utf8.encode('{"format":"..."}'));

    testWidgets('changes are shown and applied only when confirmed',
        (tester) async {
      final settings = FakeSettings({themeKey: 'light'})
        ..preview = BackupPreviewResult(changes: [
          change(BackupChangeKind.changeSetting, themeKey,
              from: 'light', to: 'dark'),
          change(BackupChangeKind.addWorkflow, 'Compress'),
        ])
        ..toApply = {themeKey: 'dark'};
      await showSettings(tester, settings, files: FakeFiles(openAnswer: file));

      await tapLink(tester, 'Restore');

      expect(settings.previewed, file);
      expect(find.text(importPreviewTitle), findsOneWidget);
      expect(find.text('Theme: Light → Dark'), findsOneWidget);
      expect(find.text('New workflow: Compress'), findsOneWidget);
      expect(find.text(importFooter), findsOneWidget);
      expect(settings.applied, 0,
          reason: 'nothing is written before confirming');

      await press(tester, 'Restore');

      expect(settings.applied, 1);
      expect(find.text('1 setting restored'), findsOneWidget);
      expect(brightness(tester), Brightness.dark,
          reason: 'the imported theme applies at once');
    });

    testWidgets('a uniform from the file is put on at once', (tester) async {
      final settings = FakeSettings()
        ..preview = BackupPreviewResult(changes: [
          change(BackupChangeKind.addSetting, uniformKey, to: 'forest'),
        ])
        ..toApply = {uniformKey: 'forest'};
      await showSettings(tester, settings, files: FakeFiles(openAnswer: file));

      await tapLink(tester, 'Restore');
      expect(find.text('Uniform: Forest'), findsOneWidget);
      await press(tester, 'Restore');

      final palette = tester.element(find.byType(SettingsScreen)).palette;
      expect(palette.field, Uniform.forest.field);
    });

    testWidgets('cancelling the preview writes nothing', (tester) async {
      final settings = FakeSettings()
        ..preview = BackupPreviewResult(changes: [
          change(BackupChangeKind.addSetting, themeKey, to: 'dark'),
        ]);
      await showSettings(tester, settings, files: FakeFiles(openAnswer: file));

      await tapLink(tester, 'Restore');
      await press(tester, 'Cancel');

      expect(settings.applied, 0);
    });

    for (final refusal in BackupRefusal.values) {
      testWidgets('a refused file says why: ${refusal.name}', (tester) async {
        final settings = FakeSettings()
          ..preview = BackupPreviewResult(refusal: refusal);
        await showSettings(tester, settings,
            files: FakeFiles(openAnswer: file));

        await tapLink(tester, 'Restore');

        expect(find.text(refusalMessage(refusal)), findsOneWidget);
        expect(find.text(importPreviewTitle), findsNothing);
        expect(settings.applied, 0);
      });
    }

    testWidgets('a file that changes nothing says so', (tester) async {
      final settings = FakeSettings();
      await showSettings(tester, settings, files: FakeFiles(openAnswer: file));

      await tapLink(tester, 'Restore');

      expect(find.text(importNothingMessage), findsOneWidget);
      expect(settings.applied, 0);
    });

    testWidgets('a file too large to read is refused before the core',
        (tester) async {
      final settings = FakeSettings();
      await showSettings(tester, settings,
          files: FakeFiles(openError: PlatformException(code: 'tooLarge')));

      await tapLink(tester, 'Restore');

      expect(find.text(refusalMessage(BackupRefusal.tooLarge)), findsOneWidget);
      expect(settings.previewed, isNull);
    });

    testWidgets('cancelling the picker does nothing', (tester) async {
      final settings = FakeSettings();
      await showSettings(tester, settings, files: FakeFiles());

      await tapLink(tester, 'Restore');

      expect(settings.previewed, isNull);
      expect(find.byType(SnackBar), findsNothing);
    });
  });

  group('the file channel', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    tearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(backupChannel, null));

    void answer(Object? Function(MethodCall) handler) =>
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
                backupChannel, (call) async => handler(call));

    test('opening asks for at most the core limit', () async {
      MethodCall? seen;
      answer((call) {
        seen = call;
        return {
          'result': 'picked',
          'bytes': Uint8List.fromList([1, 2])
        };
      });
      expect(await const BackupFiles().open(), [1, 2]);
      expect(seen!.arguments, {'maxBytes': maxBackupBytes});
    });

    test('every other answer is cancelled or an error', () async {
      answer((_) => {'result': 'cancelled'});
      expect(await const BackupFiles().open(), isNull);
      for (final reply in [
        {'result': 'tooLarge'},
        {'result': 'unreadable'},
        {'result': 'picked', 'bytes': 'not bytes'},
        null,
      ]) {
        answer((_) => reply);
        await expectLater(
            const BackupFiles().open(), throwsA(isA<PlatformException>()));
      }
    });

    test('saving reports saved, cancelled or failed', () async {
      for (final (reply, outcome) in [('saved', true), ('cancelled', false)]) {
        answer((_) => reply);
        expect(await const BackupFiles().save(Uint8List(1)), outcome);
      }
      answer((_) => 'failed');
      await expectLater(const BackupFiles().save(Uint8List(1)),
          throwsA(isA<PlatformException>()));
    });
  });
}
