// Files the tools produce (#111): app-private until the user saves them,
// deleted when the tool's screen closes, and cleared at startup if a crash
// left any behind.

import 'dart:io';

import 'package:flutter/services.dart';

import '../settings/settings_backend.dart' show backupChannel;
import '../src/rust/api/document.dart';

/// A PDF a tool produced, in app-private storage until it is discarded.
class ResultPdf {
  const ResultPdf({
    required this.path,
    required this.bytes,
    this.notices = const [],
  });

  /// The file. Only the app reads it; saving copies it where the user
  /// chooses.
  final String path;

  /// Its size.
  final int bytes;

  /// What the job found in the input, as the viewer's check does.
  final List<DocumentNotice> notices;
}

/// Saving into a folder stopped after [saved] files.
class SaveAllFailed implements Exception {
  const SaveAllFailed(this.saved);
  final int saved;
}

/// Where results are written, and how they are saved and removed.
///
/// Jobs run in `<temp>/jobs`; results are written to `<temp>/results`. Both
/// are app-private and excluded from backups.
class ResultFiles {
  ResultFiles({Directory? root}) : _root = root ?? Directory.systemTemp;

  final Directory _root;
  static var _sequence = 0;

  /// The job runner's working directory.
  String get jobsDir => '${_root.path}/jobs';

  Directory get _dir => Directory('${_root.path}/results');

  /// Removes results a crash left behind. Run at startup.
  Future<void> recover() async {
    try {
      if (_dir.existsSync()) await _dir.delete(recursive: true);
    } on FileSystemException {
      // Retried at the next start.
    }
  }

  /// A new, unused path for a result named after [stem].
  Future<File> next(String stem) async {
    await _dir.create(recursive: true);
    return File(
      '${_dir.path}/$stem-${DateTime.now().microsecondsSinceEpoch}'
      '-${_sequence++}.pdf',
    );
  }

  /// Asks the user where to save [result] as [name]. True if saved, false
  /// if the user cancelled; throws [PlatformException] if saving failed.
  Future<bool> save(ResultPdf result, String name) async {
    final answer = await backupChannel.invokeMethod<String>('save', {
      'path': result.path,
      'name': name,
      'mimeType': 'application/pdf',
    });
    if (answer == 'saved') return true;
    if (answer == 'cancelled') return false;
    throw PlatformException(code: 'failed', message: answer);
  }

  /// Asks the user for a folder and saves each of [files] in it under its
  /// name. The count saved, or null if the user cancelled; throws
  /// [SaveAllFailed] if saving stopped part way.
  Future<int?> saveAll(
    List<({ResultPdf file, String name})> files,
    String mimeType,
  ) async {
    final answer = await backupChannel.invokeMethod<Map<Object?, Object?>>(
      'saveAll',
      {
        'files': [
          for (final (:file, :name) in files)
            {'path': file.path, 'name': name, 'mimeType': mimeType},
        ],
      },
    );
    final count = answer?['count'];
    switch (answer?['result']) {
      case 'saved':
        return count is int ? count : files.length;
      case 'cancelled':
        return null;
      default:
        throw SaveAllFailed(count is int ? count : 0);
    }
  }

  /// Deletes [result].
  void discard(ResultPdf result) {
    try {
      final file = File(result.path);
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException {
      // recover() removes it at the next start.
    }
  }
}
