// Exporting and importing the settings backup (#64): the file goes where the
// user picks (Storage Access Framework on Android, Files on iOS); importing
// shows what would change and changes nothing until the user confirms.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/convert_backend.dart' show PictureFormat;
import '../theme/palette.dart';
import '../theme/text_size_provider.dart';
import '../theme/theme_mode_provider.dart';
import '../theme/uniform_provider.dart';
import '../widgets/jacket.dart';
import '../widgets/paper.dart';
import '../widgets/screens.dart';
import 'picture_format.dart';
import 'settings_backend.dart';
import 'tool_pages.dart';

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
const exportedMessage = 'Settings saved';
const exportFailedMessage = "The settings couldn't be saved.";
const notStoredMessage =
    "Settings can't be saved or restored: they aren't stored on this device.";
const importPreviewTitle = 'Restore these settings?';
const importNothingMessage = 'These settings match yours already.';
const importFailedMessage = "The settings couldn't be restored.";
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
            'nothing was restored.',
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
      uniformKey => 'Uniform',
      textSizeKey => 'Text size',
      pictureFormatKey => 'Picture format',
      toolPagesKey => "Show each tool's page first",
      _ => key,
    };

String _value(String key, String? value) {
  final known = switch (key) {
    themeKey => {for (final mode in ThemeMode.values) mode.name: mode.label},
    uniformKey => {for (final cloth in Uniform.values) cloth.name: cloth.label},
    textSizeKey => {for (final size in TextSize.values) size.name: size.label},
    pictureFormatKey => {
        for (final format in PictureFormat.values) format.name: format.label,
      },
    toolPagesKey => const {'on': 'On', 'off': 'Off'},
    _ => const <String, String>{},
  };
  return known[value] ?? value ?? '';
}

/// Exports the settings to a file the user picks.
Future<void> exportSettings(BuildContext context, WidgetRef ref) async {
  final Uint8List bytes;
  try {
    bytes = await ref.read(settingsProvider).exportBackup();
  } on UnsupportedError {
    if (context.mounted) say(context, notStoredMessage);
    return;
  } on Object {
    if (context.mounted) say(context, exportFailedMessage);
    return;
  }
  try {
    final saved = await ref.read(backupFilesProvider).save(bytes);
    if (saved && context.mounted) say(context, exportedMessage);
  } on Object {
    if (context.mounted) say(context, exportFailedMessage);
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
      say(
        context,
        error.code == 'tooLarge'
            ? refusalMessage(BackupRefusal.tooLarge)
            : importFailedMessage,
      );
    }
    return;
  } on Object {
    if (context.mounted) say(context, importFailedMessage);
    return;
  }
  if (bytes == null || !context.mounted) return;
  final BackupPreviewResult preview;
  try {
    preview = await settings.previewBackup(bytes);
  } on UnsupportedError {
    if (context.mounted) say(context, notStoredMessage);
    return;
  } on Object {
    if (context.mounted) say(context, importFailedMessage);
    return;
  }
  if (!context.mounted) return;
  final refusal = preview.refusal;
  if (refusal != null) {
    say(context, refusalMessage(refusal));
    return;
  }
  if (preview.changes.isEmpty) {
    say(context, importNothingMessage);
    return;
  }
  final confirmed = await showPaperSheet<bool>(
    context,
    title: importPreviewTitle,
    children: (sheet) => [
      for (final change in preview.changes)
        PaperRow(title: changeLine(change), strong: false),
      const Hint(importFooter),
      LinkButton(
        'Cancel',
        onPressed: () => Navigator.of(sheet).pop(false),
        alignment: Alignment.centerLeft,
      ),
    ],
    jacket: (sheet) => JacketBar(
      JacketAction('Restore', () => Navigator.of(sheet).pop(true)),
    ),
  );
  if (confirmed != true || !context.mounted) return;
  try {
    final changed = await settings.applyBackup();
    // Everything that reads a setting reads it again, and the app icon
    // follows the uniform.
    ref
      ..invalidate(themeModeProvider)
      ..invalidate(textSizeProvider)
      ..invalidate(pictureFormatProvider)
      ..invalidate(toolPagesProvider)
      ..invalidate(uniformProvider);
    if (context.mounted) {
      say(context,
          changed == 1 ? '1 setting restored' : '$changed settings restored');
    }
  } on Object {
    if (context.mounted) say(context, importFailedMessage);
  }
}
