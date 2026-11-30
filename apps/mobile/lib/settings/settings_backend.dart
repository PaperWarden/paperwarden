// The app's settings, kept in PaperWarden's local database (#64, ADR-0006),
// and their manual backup.
//
// `main` opens the database through the Rust core before the app starts and
// overrides [settingsProvider] with it. Everything that reads or writes a
// setting goes through [SettingsBackend], so widget tests use
// [MemorySettings] instead.

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../src/rust/api/settings.dart' as rust;

export '../src/rust/api/settings.dart'
    show BackupChange, BackupChangeKind, BackupPreview, BackupRefusal;

/// The channel for the database location and the backup file
/// (`MainActivity.kt`, `AppDelegate.swift`).
const backupChannel = MethodChannel('dev.paperwarden/backup');

/// Reads and writes settings, and moves them in and out as a backup file.
abstract interface class SettingsBackend {
  /// A setting's value, or `null` if it was never set.
  String? read(String key);

  /// Stores a setting.
  void write(String key, String value);

  /// Removes a setting, so its default applies again.
  void delete(String key);

  /// The backup file: settings and saved workflows only.
  Future<Uint8List> exportBackup();

  /// Checks a backup file and lists what importing it would change. Nothing
  /// is written until [applyBackup].
  Future<BackupPreviewResult> previewBackup(Uint8List bytes);

  /// Writes the backup last previewed, and returns how many entries changed.
  Future<int> applyBackup();
}

/// A preview, decoupled from the generated type so fakes can build one.
class BackupPreviewResult {
  const BackupPreviewResult({this.refusal, this.changes = const []});

  final rust.BackupRefusal? refusal;
  final List<rust.BackupChange> changes;
}

/// The settings for this run. `main` overrides it with the database.
final settingsProvider = Provider<SettingsBackend>((ref) => MemorySettings());

/// Settings in the local database, through the Rust core.
class StoreSettings implements SettingsBackend {
  StoreSettings(this._store);

  final rust.SettingsStore _store;

  /// The database handle, shared with the job-history controls (#63).
  rust.SettingsStore get store => _store;

  @override
  String? read(String key) => _store.value(key: key);

  @override
  void write(String key, String value) =>
      _store.setValue(key: key, value: value);

  @override
  void delete(String key) => _store.removeValue(key: key);

  @override
  Future<Uint8List> exportBackup() => _store.exportBackup();

  @override
  Future<BackupPreviewResult> previewBackup(Uint8List bytes) async {
    final preview = await _store.previewBackup(bytes: bytes);
    return BackupPreviewResult(
      refusal: preview.refusal,
      changes: preview.changes,
    );
  }

  @override
  Future<int> applyBackup() => _store.applyBackup();
}

/// Settings kept in memory for this run only: widget tests, and the
/// fallback when the database cannot be opened.
class MemorySettings implements SettingsBackend {
  MemorySettings([Map<String, String>? values]) : values = {...?values};

  final Map<String, String> values;

  @override
  String? read(String key) => values[key];

  @override
  void write(String key, String value) => values[key] = value;

  @override
  void delete(String key) => values.remove(key);

  @override
  Future<Uint8List> exportBackup() =>
      throw UnsupportedError('settings are not stored on this device');

  @override
  Future<BackupPreviewResult> previewBackup(Uint8List bytes) =>
      throw UnsupportedError('settings are not stored on this device');

  @override
  Future<int> applyBackup() =>
      throw UnsupportedError('settings are not stored on this device');
}

/// Opens the settings database in the platform's app-private directory
/// that is excluded from backups. Falls back to [MemorySettings] (settings
/// then last for this run only) if there is no such directory or the
/// database cannot be opened.
Future<SettingsBackend> openSettingsBackend() async {
  try {
    final dir = await backupChannel.invokeMethod<String>('databaseDir');
    if (dir == null || dir.isEmpty) return MemorySettings();
    return StoreSettings(
      await rust.openSettings(path: '$dir/paperwarden.db'),
    );
  } on Object {
    return MemorySettings();
  }
}
