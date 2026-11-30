// Exporting and importing the settings backup (#64): the file goes where the
// user picks (Storage Access Framework on Android, Files on iOS); importing
// shows what would change and changes nothing until the user confirms.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../theme/palette.dart';
import '../theme/theme_mode_provider.dart';
import '../theme/tokens.dart';
import 'settings_backend.dart';

/// The largest backup file read, in bytes: the core's limit
/// (`MAX_BACKUP_BYTES`).
const maxBackupBytes = 8 * 1024 * 1024;

/// The name offered when saving.
const backupFileName = 'PaperWarden settings.json';

/// Saves and opens backup files through the platform's file pickers.
class BackupFiles {
  const BackupFiles();

  /// Asks the user where to save [bytes]. True if saved, false if the user
  /// cancelled; throws [PlatformException] if saving failed.
  Future<bool> save(Uint8List bytes) async {
    final answer = await backupChannel.invokeMethod<String>('save', {
      'bytes': bytes,
      'name': backupFileName,
    });
    if (answer == 'saved') return true;
    if (answer == 'cancelled') return false;
    throw PlatformException(code: 'failed', message: answer);
  }

  /// Asks the user for a backup file and returns its bytes, `null` if the
  /// user cancelled. Throws [PlatformException] with code `tooLarge` or
  /// `unreadable`.
  Future<Uint8List?> open() async {
    final answer = await backupChannel.invokeMapMethod<String, Object?>(
      'open',
      {'maxBytes': maxBackupBytes},
    );
    switch (answer?['result']) {
      case 'picked':
        final bytes = answer?['bytes'];
        if (bytes is Uint8List && bytes.length <= maxBackupBytes) return bytes;
        throw PlatformException(code: 'unreadable');
      case 'cancelled':
        return null;
      case 'tooLarge':
        throw PlatformException(code: 'tooLarge');
      default:
        throw PlatformException(code: 'unreadable');
    }
  }
}

/// The file pickers. Tests override it.
final backupFilesProvider = Provider<BackupFiles>((ref) => const BackupFiles());

// Wording.
const exportTitle = 'Export settings';
const exportSubtitle = 'Settings and saved workflows, to a file you choose';
const importTitle = 'Import settings';
const importSubtitle = 'From a PaperWarden settings file';
const exportedMessage = 'Settings exported';
const exportFailedMessage = "The settings couldn't be saved.";
const notStoredMessage =
    "Settings can't be exported or imported: they aren't stored on this device.";
const importPreviewTitle = 'Import these settings?';
const importNothingMessage = 'These settings match yours already.';
const importFailedMessage = "The settings couldn't be imported.";
const importFooter =
    'Nothing is deleted, and nothing in the file is run. Your documents, '
    'history and search index are not part of it.';

/// Why a file was refused, in plain words.
String refusalMessage(BackupRefusal refusal) => switch (refusal) {
      BackupRefusal.tooLarge => 'This file is too large to be a settings file.',
      BackupRefusal.notABackup => "This isn't a PaperWarden settings file.",
      BackupRefusal.newerVersion =>
        'This settings file is from a newer version of PaperWarden. Update '
            'PaperWarden first.',
      BackupRefusal.invalidEntry =>
        'This settings file has entries PaperWarden does not accept, so '
            'nothing was imported.',
    };

/// One change, in plain words.
String changeLine(BackupChange change) => switch (change.kind) {
      BackupChangeKind.addSetting =>
        '${_settingName(change.name)}: ${_value(change.name, change.to)}',
      BackupChangeKind.changeSetting =>
        '${_settingName(change.name)}: ${_value(change.name, change.from)} → '
            '${_value(change.name, change.to)}',
      BackupChangeKind.addWorkflow => 'New workflow: ${change.name}',
      BackupChangeKind.replaceWorkflow => 'Replaced workflow: ${change.name}',
    };

String _settingName(String key) => switch (key) {
      themeKey => 'Theme',
      _ => key,
    };

String _value(String key, String? value) {
  if (key == themeKey) {
    for (final mode in ThemeMode.values) {
      if (mode.name == value) return mode.label;
    }
  }
  return value ?? '';
}

void _say(BuildContext context, String message) => ScaffoldMessenger.of(context)
    .showSnackBar(SnackBar(content: Text(message)));

/// Exports the settings to a file the user picks.
Future<void> exportSettings(BuildContext context, WidgetRef ref) async {
  final Uint8List bytes;
  try {
    bytes = await ref.read(settingsProvider).exportBackup();
  } on UnsupportedError {
    if (context.mounted) _say(context, notStoredMessage);
    return;
  } on Object {
    if (context.mounted) _say(context, exportFailedMessage);
    return;
  }
  try {
    final saved = await ref.read(backupFilesProvider).save(bytes);
    if (saved && context.mounted) _say(context, exportedMessage);
  } on Object {
    if (context.mounted) _say(context, exportFailedMessage);
  }
}

/// Imports a settings file the user picks, after showing what it changes.
Future<void> importSettings(BuildContext context, WidgetRef ref) async {
  final settings = ref.read(settingsProvider);
  final Uint8List? bytes;
  try {
    bytes = await ref.read(backupFilesProvider).open();
  } on PlatformException catch (error) {
    if (context.mounted) {
      _say(
        context,
        error.code == 'tooLarge'
            ? refusalMessage(BackupRefusal.tooLarge)
            : importFailedMessage,
      );
    }
    return;
  } on Object {
    if (context.mounted) _say(context, importFailedMessage);
    return;
  }
  if (bytes == null || !context.mounted) return;
  final BackupPreviewResult preview;
  try {
    preview = await settings.previewBackup(bytes);
  } on UnsupportedError {
    if (context.mounted) _say(context, notStoredMessage);
    return;
  } on Object {
    if (context.mounted) _say(context, importFailedMessage);
    return;
  }
  if (!context.mounted) return;
  final refusal = preview.refusal;
  if (refusal != null) {
    _say(context, refusalMessage(refusal));
    return;
  }
  if (preview.changes.isEmpty) {
    _say(context, importNothingMessage);
    return;
  }
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => _ImportPreview(changes: preview.changes),
  );
  if (confirmed != true || !context.mounted) return;
  try {
    final changed = await settings.applyBackup();
    // Everything that reads a setting reads it again.
    ref.invalidate(themeModeProvider);
    if (context.mounted) {
      _say(context,
          changed == 1 ? '1 setting imported' : '$changed settings imported');
    }
  } on Object {
    if (context.mounted) _say(context, importFailedMessage);
  }
}

class _ImportPreview extends StatelessWidget {
  const _ImportPreview({required this.changes});

  final List<BackupChange> changes;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    return AlertDialog(
      title: const Text(importPreviewTitle),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final change in changes) ...[
              Text('•  ${changeLine(change)}',
                  style: text.bodyMedium?.copyWith(color: palette.text)),
              const SizedBox(height: Space.xs),
            ],
            const SizedBox(height: Space.sm),
            Text(importFooter,
                style: text.bodySmall?.copyWith(color: palette.textSecondary)),
          ],
        ),
      ),
      actions: [
        TextButton(
          style: TextButton.styleFrom(foregroundColor: palette.text),
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Import'),
        ),
      ],
    );
  }
}
