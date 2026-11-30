// Runs on a device or emulator against the real platform adapter and Rust
// core (#64): settings live in the database in app-private storage excluded
// from backups, survive reopening, and move through a backup file.
//
//   flutter test integration_test/settings_test.dart -d <device>

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:paperwarden/settings/settings_backend.dart';
import 'package:paperwarden/src/rust/api/settings.dart' as rust;
import 'package:paperwarden/src/rust/frb_generated.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(RustLib.init);

  test('the database lives in app-private storage excluded from backups',
      () async {
    final dir = await backupChannel.invokeMethod<String>('databaseDir');
    expect(dir, '/data/user/0/dev.paperwarden.paperwarden/no_backup');
    final settings = await openSettingsBackend();
    expect(settings, isA<StoreSettings>());
    expect(File('$dir/paperwarden.db').existsSync(), isTrue);
  });

  test('a setting survives reopening the database', () async {
    final first = await openSettingsBackend();
    first.write('test.reopen', 'kept');
    final second = await openSettingsBackend();
    expect(second.read('test.reopen'), 'kept');
    second.delete('test.reopen');
    expect(first.read('test.reopen'), isNull);
  });

  test('a backup moves settings to another database, after a preview',
      () async {
    final source = await openSettingsBackend();
    source.write('test.backup', 'moved');
    final bytes = await source.exportBackup();
    source.delete('test.backup');

    final other = await Directory.systemTemp.createTemp('pw-settings');
    addTearDown(() => other.delete(recursive: true));
    final target =
        StoreSettings(await rust.openSettings(path: '${other.path}/other.db'));
    final preview = await target.previewBackup(bytes);
    expect(preview.refusal, isNull);
    expect(
      preview.changes.map((change) => (change.kind, change.name, change.to)),
      contains((rust.BackupChangeKind.addSetting, 'test.backup', 'moved')),
    );
    expect(target.read('test.backup'), isNull,
        reason: 'previewing writes nothing');
    expect(await target.applyBackup(), preview.changes.length);
    expect(target.read('test.backup'), 'moved');

    final refused = await target
        .previewBackup(Uint8List.fromList('%PDF-1.7 not a backup'.codeUnits));
    expect(refused.refusal, rust.BackupRefusal.notABackup);
  });
}
