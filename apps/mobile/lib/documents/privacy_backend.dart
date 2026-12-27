// What the Privacy tool needs from the core (roadmap phase 7): the privacy
// check, which is PaperWarden's pre-check run in the app and writes
// nothing, and a clean copy, which is a qpdf transform in the isolated
// service.
//
// The screen talks to [PrivacyBackend] only, so widget tests can drive
// every state without the Rust library or a device.

import '../src/rust/api/document.dart';
import '../src/rust/api/probe.dart';
import '../src/rust/api/transform.dart';
import 'pdf_tools_backend.dart';
import 'viewer_backend.dart';

export '../src/rust/api/document.dart'
    show PdfHiddenData, PdfInspection, PdfProperty;
export '../src/rust/api/transform.dart' show PdfClean;
export 'result_files.dart' show ResultPdf;

/// Inspects and cleans PDFs. [inspect] and [clean] throw [BridgeError] on
/// failure.
abstract interface class PrivacyBackend {
  /// What the PDF at [path] carries besides its pages.
  Future<PdfInspection> inspect(String path, ViewerCancel cancel);

  /// A copy of the PDF at [path] without what [clean] chooses.
  Future<ResultPdf> clean(String path, PdfClean clean, ViewerCancel cancel);

  /// Asks the user where to save [result] as [name]. True if saved, false
  /// if the user cancelled; throws `PlatformException` if saving failed.
  Future<bool> save(ResultPdf result, String name);

  /// Deletes [result].
  void discard(ResultPdf result);
}

/// The real backend: the Rust core, with qpdf in the isolated service.
class CorePrivacyBackend implements PrivacyBackend {
  CorePrivacyBackend({PdfToolsBackend? tools})
      : _tools = tools ?? CorePdfToolsBackend();

  final PdfToolsBackend _tools;

  @override
  Future<PdfInspection> inspect(String path, ViewerCancel cancel) async {
    final handle = CancelHandle();
    final release = cancel.onCancel(handle.cancel);
    try {
      return await inspectPdf(path: path, cancel: handle);
    } finally {
      release();
      handle.dispose();
    }
  }

  @override
  Future<ResultPdf> clean(String path, PdfClean clean, ViewerCancel cancel) =>
      _tools.transform(
        path,
        PdfTransform(
          kind: PdfTransformKind.sanitize,
          quarterTurns: 0,
          firstPage: 1,
          password: '',
          ownerPassword: '',
          compressLevel: PdfCompressLevel.balanced,
          clean: clean,
          order: noOrder,
        ),
        cancel,
      );

  @override
  Future<bool> save(ResultPdf result, String name) => _tools.save(result, name);

  @override
  void discard(ResultPdf result) => _tools.discard(result);
}
