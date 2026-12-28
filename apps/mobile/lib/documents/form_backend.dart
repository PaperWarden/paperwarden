// What the form tool needs from the core (roadmap phase 10): the fields a PDF
// has, and a filled-in copy. qpdf does both in the isolated service.
//
// The screen talks to [FormBackend] only, so widget tests can drive every
// state without the Rust library or a device.

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../src/rust/api/form.dart' as bridge;
import '../src/rust/api/probe.dart';
import '../src/rust/api/transform.dart';
import 'pdf_tools_backend.dart';
import 'render_service.dart';
import 'result_files.dart';
import 'viewer_backend.dart';

export '../src/rust/api/form.dart' show FormField, FormFieldKind;
export 'result_files.dart' show ResultPdf;

/// The core the form tool uses. Tests override it.
final formBackendProvider = Provider<FormBackend>((ref) => CoreFormBackend());

/// `paperwarden_qpdf::form::MAX_VALUE_CHARS`.
const maxAnswerCharacters = 4000;

/// Reads and fills in forms. [read] and [fill] throw [BridgeError] on
/// failure.
abstract interface class FormBackend {
  /// The fields of the PDF at [path] that can be filled in.
  Future<List<bridge.FormField>> read(String path, ViewerCancel cancel);

  /// Whether every character of [text] can be written in a field.
  bool canWrite(String text);

  /// A copy of the PDF at [path] with [answers], by field number, filled in.
  Future<ResultPdf> fill(
    String path,
    Map<int, String> answers,
    ViewerCancel cancel,
  );

  /// Asks the user where to save [result] as [name]. True if saved, false
  /// if the user cancelled; throws `PlatformException` if saving failed.
  Future<bool> save(ResultPdf result, String name);

  /// Deletes [result].
  void discard(ResultPdf result);
}

/// The real backend: the Rust core, with qpdf in the isolated service.
class CoreFormBackend implements FormBackend {
  CoreFormBackend({ResultFiles? files}) : this._(files ?? ResultFiles());

  CoreFormBackend._(this._files) : _tools = CorePdfToolsBackend(files: _files);

  final ResultFiles _files;
  final PdfToolsBackend _tools;

  @override
  Future<List<bridge.FormField>> read(String path, ViewerCancel cancel) async {
    final handle = CancelHandle();
    final release = cancel.onCancel(handle.cancel);
    try {
      return await bridge.readForm(
        path: path,
        jobsDir: _files.jobsDir,
        cancel: handle,
        engine: transformInService,
      );
    } finally {
      release();
      handle.dispose();
    }
  }

  @override
  bool canWrite(String text) => bridge.formTextDrawable(text: text);

  @override
  Future<ResultPdf> fill(
    String path,
    Map<int, String> answers,
    ViewerCancel cancel,
  ) =>
      _tools.transform(
        path,
        PdfTransform(
          kind: PdfTransformKind.fillForm,
          quarterTurns: 0,
          firstPage: 1,
          password: '',
          ownerPassword: '',
          compressLevel: PdfCompressLevel.balanced,
          clean: noClean,
          order: noOrder,
          answers: [
            for (final MapEntry(key: field, :value) in answers.entries)
              FormAnswer(field: field, value: value),
          ],
        ),
        cancel,
      );

  @override
  Future<bool> save(ResultPdf result, String name) => _tools.save(result, name);

  @override
  void discard(ResultPdf result) => _tools.discard(result);
}
