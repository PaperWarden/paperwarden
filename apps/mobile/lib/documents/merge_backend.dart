// What the merge screen needs from the core (#111): merge picked PDFs
// through the job runner, with qpdf in the isolated service, and save the
// result where the user chooses.
//
// The screen talks to [MergeBackend] only, so widget tests can drive every
// state without the Rust library or a device.

import '../src/rust/api/probe.dart';
import '../src/rust/api/transform.dart';
import 'render_service.dart';
import 'result_files.dart';
import 'viewer_backend.dart';

export 'result_files.dart' show ResultPdf;

/// The most PDFs one merge takes: the job runner's `MAX_INPUTS`.
const maxMergeInputs = 32;

/// Merges and saves PDFs. [merge] throws [BridgeError] on failure.
abstract interface class MergeBackend {
  /// Merges the PDFs at [paths], in order, into a new file.
  Future<ResultPdf> merge(List<String> paths, ViewerCancel cancel);

  /// Asks the user where to save [merged] as [name]. True if saved, false
  /// if the user cancelled; throws [PlatformException] if saving failed.
  Future<bool> save(ResultPdf merged, String name);

  /// Deletes [merged].
  void discard(ResultPdf merged);
}

/// The real backend: the Rust core, with qpdf in the isolated service.
class CoreMergeBackend implements MergeBackend {
  CoreMergeBackend({ResultFiles? files}) : _files = files ?? ResultFiles();

  final ResultFiles _files;

  @override
  Future<ResultPdf> merge(List<String> paths, ViewerCancel cancel) async {
    final destination = await _files.next('merged');
    final handle = CancelHandle();
    final release = cancel.onCancel(handle.cancel);
    try {
      final result = await mergePdfs(
        paths: paths,
        jobsDir: _files.jobsDir,
        destination: destination.path,
        cancel: handle,
        engine: mergeInService,
      );
      return ResultPdf(
        path: destination.path,
        bytes: result.bytes.toInt(),
        notices: result.notices,
      );
    } on Object {
      if (destination.existsSync()) destination.deleteSync();
      rethrow;
    } finally {
      release();
      handle.dispose();
    }
  }

  @override
  Future<bool> save(ResultPdf merged, String name) => _files.save(merged, name);

  @override
  void discard(ResultPdf merged) => _files.discard(merged);
}
