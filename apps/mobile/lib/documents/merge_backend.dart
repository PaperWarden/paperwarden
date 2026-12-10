// What the merge screen needs from the core (#111): merge picked PDFs
// through the job runner, with qpdf in the isolated service, and save the
// result where the user chooses.
//
// The screen talks to [MergeBackend] only, so widget tests can drive every
// state without the Rust library or a device.

import 'dart:io';

import 'package:flutter/services.dart';

import '../settings/settings_backend.dart' show backupChannel;
import '../src/rust/api/document.dart';
import '../src/rust/api/probe.dart';
import '../src/rust/api/transform.dart';
import 'render_service.dart';
import 'viewer_backend.dart';

/// The most PDFs one merge takes: the job runner's `MAX_INPUTS`.
const maxMergeInputs = 32;

/// A merged PDF in app-private storage, until [MergeBackend.discard].
class MergedPdf {
  const MergedPdf({
    required this.path,
    required this.bytes,
    this.notices = const [],
  });

  /// The merged file. Only the app reads it; [MergeBackend.save] copies it
  /// where the user chooses.
  final String path;

  /// Its size.
  final int bytes;

  /// What the merge job found in the inputs, as the viewer's check does.
  final List<DocumentNotice> notices;
}

/// Merges and saves PDFs. [merge] throws [BridgeError] on failure.
abstract interface class MergeBackend {
  /// Merges the PDFs at [paths], in order, into a new file.
  Future<MergedPdf> merge(List<String> paths, ViewerCancel cancel);

  /// Asks the user where to save [merged] as [name]. True if saved, false
  /// if the user cancelled; throws [PlatformException] if saving failed.
  Future<bool> save(MergedPdf merged, String name);

  /// Deletes [merged].
  void discard(MergedPdf merged);
}

/// The real backend: the Rust core, with qpdf in the isolated service.
///
/// Jobs run in `<temp>/jobs`; results are written to `<temp>/merged`. Both
/// are app-private and excluded from backups, and [recover] empties
/// `merged` at startup.
class CoreMergeBackend implements MergeBackend {
  CoreMergeBackend({Directory? root}) : _root = root ?? Directory.systemTemp;

  final Directory _root;
  var _sequence = 0;

  String get _jobsDir => '${_root.path}/jobs';
  Directory get _mergedDir => Directory('${_root.path}/merged');

  /// Removes results a crash left behind. Run at startup.
  Future<void> recover() async {
    try {
      if (_mergedDir.existsSync()) await _mergedDir.delete(recursive: true);
    } on FileSystemException {
      // Retried at the next start.
    }
  }

  @override
  Future<MergedPdf> merge(List<String> paths, ViewerCancel cancel) async {
    await _mergedDir.create(recursive: true);
    final destination = File(
      '${_mergedDir.path}/merged-${DateTime.now().microsecondsSinceEpoch}'
      '-${_sequence++}.pdf',
    );
    final handle = CancelHandle();
    cancel.onCancel(handle.cancel);
    try {
      final result = await mergePdfs(
        paths: paths,
        jobsDir: _jobsDir,
        destination: destination.path,
        cancel: handle,
        engine: mergeInService,
      );
      return MergedPdf(
        path: destination.path,
        bytes: result.bytes.toInt(),
        notices: result.notices,
      );
    } on Object {
      if (destination.existsSync()) destination.deleteSync();
      rethrow;
    } finally {
      handle.dispose();
    }
  }

  @override
  Future<bool> save(MergedPdf merged, String name) async {
    final answer = await backupChannel.invokeMethod<String>('save', {
      'path': merged.path,
      'name': name,
      'mimeType': 'application/pdf',
    });
    if (answer == 'saved') return true;
    if (answer == 'cancelled') return false;
    throw PlatformException(code: 'failed', message: answer);
  }

  @override
  void discard(MergedPdf merged) {
    try {
      final file = File(merged.path);
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException {
      // recover() removes it at the next start.
    }
  }
}
