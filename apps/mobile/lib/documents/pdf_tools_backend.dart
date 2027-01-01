// What the PDF tools need from the core: run one structural transform
// (rotate, extract, add or remove a password, repair) through the job
// runner, with qpdf in the isolated service, and save the result where the
// user chooses.
//
// The screen talks to [PdfToolsBackend] only, so widget tests can drive
// every state without the Rust library or a device.

import 'dart:typed_data';

import '../src/rust/api/probe.dart';
import '../src/rust/api/transform.dart';
import 'render_service.dart';
import 'result_files.dart';
import 'viewer_backend.dart';

export 'result_files.dart' show ResultPdf;

/// No page order: every transform but Arrange.
final noOrder = Uint32List(0);

/// A transform that cleans nothing: every kind but Sanitize.
const noClean = PdfClean(
  metadata: false,
  active: false,
  attachments: false,
  links: false,
  comments: false,
);

/// A transform of [kind], with what the others need left at nothing.
PdfTransform pdfTransform(
  PdfTransformKind kind, {
  int quarterTurns = 0,
  int firstPage = 1,
  int? lastPage,
  String password = '',
  String ownerPassword = '',
  PdfCompressLevel compressLevel = PdfCompressLevel.balanced,
  PdfClean clean = noClean,
  Uint32List? order,
  PdfSignature? signature,
  PdfRedaction? redaction,
}) =>
    PdfTransform(
      kind: kind,
      quarterTurns: quarterTurns,
      firstPage: firstPage,
      lastPage: lastPage,
      password: password,
      ownerPassword: ownerPassword,
      compressLevel: compressLevel,
      clean: clean,
      order: order ?? noOrder,
      signature: signature,
      redaction: redaction,
    );

/// Transforms and saves PDFs. [transform] throws [BridgeError] on failure.
abstract interface class PdfToolsBackend {
  /// Applies [transform] to the PDF at [path], into a new file.
  Future<ResultPdf> transform(
    String path,
    PdfTransform transform,
    ViewerCancel cancel,
  );

  /// Asks the user where to save [result] as [name]. True if saved, false
  /// if the user cancelled; throws `PlatformException` if saving failed.
  Future<bool> save(ResultPdf result, String name);

  /// Deletes [result].
  void discard(ResultPdf result);
}

/// The real backend: the Rust core, with qpdf in the isolated service.
class CorePdfToolsBackend implements PdfToolsBackend {
  CorePdfToolsBackend({ResultFiles? files}) : _files = files ?? ResultFiles();

  final ResultFiles _files;

  @override
  Future<ResultPdf> transform(
    String path,
    PdfTransform transform,
    ViewerCancel cancel,
  ) async {
    final destination = await _files.next(transform.kind.name);
    final handle = CancelHandle();
    final release = cancel.onCancel(handle.cancel);
    try {
      final result = await transformPdf(
        path: path,
        jobsDir: _files.jobsDir,
        destination: destination.path,
        transform: transform,
        cancel: handle,
        engine: transformInService,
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
  Future<bool> save(ResultPdf result, String name) => _files.save(result, name);

  @override
  void discard(ResultPdf result) => _files.discard(result);
}
