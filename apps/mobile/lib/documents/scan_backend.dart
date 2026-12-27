// What the scan screen needs from the core (#117): turn a photo into a
// corrected one-page PDF in the isolated service, combine the pages into one
// document with the merge job, and save it where the user chooses.
//
// The screen talks to [ScanBackend] only, so widget tests can drive every
// state without the Rust library or a device.

import '../src/rust/api/probe.dart';
import '../src/rust/api/scan.dart';

export '../src/rust/api/scan.dart' show ScanMode;
import 'merge_backend.dart';
import 'render_service.dart';
import 'result_files.dart';
import 'viewer_backend.dart';

export 'result_files.dart' show ResultPdf;

/// The most pages one scan holds: the merge job's input limit.
const maxScanPages = maxMergeInputs;

/// Scans pages and makes them one PDF. [scan] and [combine] throw
/// [BridgeError] on failure.
abstract interface class ScanBackend {
  /// Makes the PNG or JPEG photo at [path] a one-page PDF: corrected for
  /// [ScanMode.correct], kept as it is on that page for the others (#121).
  Future<ResultPdf> scan(
    String path,
    ViewerCancel cancel, {
    ScanMode mode = ScanMode.correct,
  });

  /// The document made of [pages], in order: the page itself for one, a
  /// new merged file for more.
  Future<ResultPdf> combine(List<ResultPdf> pages, ViewerCancel cancel);

  /// Asks the user where to save [document] as [name]. True if saved, false
  /// if the user cancelled; throws [PlatformException] if saving failed.
  Future<bool> save(ResultPdf document, String name);

  /// Deletes [pdf].
  void discard(ResultPdf pdf);
}

/// The real backend: the Rust core, with the correction and qpdf in the
/// isolated service.
class CoreScanBackend implements ScanBackend {
  CoreScanBackend({ResultFiles? files, MergeBackend? merge})
      : _files = files ?? ResultFiles(),
        _merge = merge ?? CoreMergeBackend(files: files);

  final ResultFiles _files;
  final MergeBackend _merge;

  @override
  Future<ResultPdf> scan(
    String path,
    ViewerCancel cancel, {
    ScanMode mode = ScanMode.correct,
  }) async {
    final destination = await _files.next('scan-page');
    final handle = CancelHandle();
    final release = cancel.onCancel(handle.cancel);
    try {
      final page = await scanPhoto(
        path: path,
        jobsDir: _files.jobsDir,
        destination: destination.path,
        mode: mode,
        cancel: handle,
        engine: scanInService,
      );
      return ResultPdf(path: destination.path, bytes: page.bytes.toInt());
    } on Object {
      if (destination.existsSync()) destination.deleteSync();
      rethrow;
    } finally {
      release();
      handle.dispose();
    }
  }

  @override
  Future<ResultPdf> combine(List<ResultPdf> pages, ViewerCancel cancel) async {
    if (pages.length == 1) return pages.single;
    return _merge.merge([for (final page in pages) page.path], cancel);
  }

  @override
  Future<bool> save(ResultPdf document, String name) =>
      _files.save(document, name);

  @override
  void discard(ResultPdf pdf) => _files.discard(pdf);
}
