// Searching a PDF's text, with PDFium in the isolated service: for text that
// looks sensitive, or for words the user typed.
//
// Screens talk to [FindBackend] only, so widget tests can drive every state
// without the Rust library or a device.

import 'dart:io';
import 'dart:ui';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../src/rust/api/find.dart';
import '../src/rust/api/probe.dart';
import 'render_service.dart';
import 'viewer_backend.dart';

/// The search the screens use. Tests override it.
final findBackendProvider = Provider<FindBackend>((ref) => CoreFindBackend());

/// `paperwarden_core::sensitive::MAX_QUERY_CHARS`.
const maxFindCharacters = 100;

/// Searches PDFs. [find] throws [BridgeError] on failure.
abstract interface class FindBackend {
  /// Finds [words] in the PDF at [path], whatever their case; without them,
  /// text that looks sensitive.
  Future<PdfFindings> find(String path, ViewerCancel cancel, {String? words});
}

/// The real backend: the Rust core, with PDFium in the isolated service.
class CoreFindBackend implements FindBackend {
  CoreFindBackend({Directory? root}) : _root = root ?? Directory.systemTemp;

  final Directory _root;

  @override
  Future<PdfFindings> find(
    String path,
    ViewerCancel cancel, {
    String? words,
  }) async {
    final handle = CancelHandle();
    final release = cancel.onCancel(handle.cancel);
    try {
      return await findInPdf(
        path: path,
        jobsDir: '${_root.path}/jobs',
        words: words,
        cancel: handle,
        engine: findInService,
      );
    } finally {
      release();
      handle.dispose();
    }
  }
}

/// Where [find] is, one box for each line, in fractions of the page.
List<Rect> boxesOf(PdfFind find) => [
      for (var i = 0; i + 3 < find.areas.length; i += 4)
        Rect.fromLTWH(
          find.areas[i] / 65535,
          find.areas[i + 1] / 65535,
          find.areas[i + 2] / 65535,
          find.areas[i + 3] / 65535,
        ),
    ];
