// What the viewer needs from the core (#90): check a PDF, and render one page
// of it through the isolated render service.
//
// The screen talks to [ViewerBackend] only, so widget tests can drive every
// state without the Rust library or a device.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../src/rust/api/document.dart';
import '../src/rust/api/probe.dart';
import '../src/rust/api/render.dart';
import 'render_service.dart';

/// A way to stop a check or a render. The core stops at its next check and
/// the call ends with a [BridgeErrorKind.cancelled] error.
class ViewerCancel {
  final _listeners = <void Function()>[];
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final listeners = [..._listeners];
    _listeners.clear();
    for (final listener in listeners) {
      listener();
    }
  }

  /// Runs [listener] on [cancel], or now if already cancelled.
  ///
  /// Returns what takes [listener] off again. One [ViewerCancel] can cover
  /// several calls in turn, so each must do that before it disposes what the
  /// listener uses: a leftover would throw, and the call that is running
  /// would not be stopped.
  void Function() onCancel(void Function() listener) {
    if (_cancelled) {
      listener();
    } else {
      _listeners.add(listener);
    }
    return () => _listeners.remove(listener);
  }
}

/// One rendered page. The caller must [dispose] it when the page leaves the
/// screen, which releases its pixels.
class PageImage {
  PageImage({
    required this.image,
    required this.pageCount,
    required this.text,
    this.notices = const [],
  });

  final ui.Image image;

  /// Pages in the document.
  final int pageCount;

  /// The page's text, for screen readers; empty if it has none.
  final String text;

  /// What the render job found, as the check did.
  final List<DocumentNotice> notices;

  void dispose() => image.dispose();
}

/// Checks and renders PDFs. Calls throw [BridgeError] on failure.
abstract interface class ViewerBackend {
  /// Whether the document opens, and what the user must be told about it.
  Future<DocumentCheck> check(String path, ViewerCancel cancel);

  /// Renders page [page] (from 0) to fit [maxWidth] × [maxHeight] pixels.
  Future<PageImage> render(
    String path, {
    required int page,
    required int maxWidth,
    required int maxHeight,
    required ViewerCancel cancel,
  });
}

/// The real backend: the Rust core, with PDFium in the isolated service on
/// Android and in the app, behind the pre-check, on iOS ([renderEngine]).
///
/// Jobs run in `<temp>/jobs`; a rendered page is written to `<temp>/pages`,
/// read into memory and deleted at once. Both are app-private and excluded
/// from backups, and [recover] empties them at startup.
class CoreViewerBackend implements ViewerBackend {
  CoreViewerBackend({Directory? root}) : _root = root ?? Directory.systemTemp;

  final Directory _root;
  var _sequence = 0;

  String get _jobsDir => '${_root.path}/jobs';
  Directory get _pagesDir => Directory('${_root.path}/pages');

  /// Removes what a crash left behind. Run at startup, before any render.
  Future<void> recover() async {
    try {
      await recoverJobs(jobsDir: _jobsDir);
    } on Object {
      // Retried at the next start.
    }
    try {
      if (_pagesDir.existsSync()) await _pagesDir.delete(recursive: true);
    } on FileSystemException {
      // Retried at the next start.
    }
  }

  @override
  Future<DocumentCheck> check(String path, ViewerCancel cancel) =>
      _withHandle(cancel, (handle) => checkPdf(path: path, cancel: handle));

  @override
  Future<PageImage> render(
    String path, {
    required int page,
    required int maxWidth,
    required int maxHeight,
    required ViewerCancel cancel,
  }) async {
    await _pagesDir.create(recursive: true);
    final destination = File('${_pagesDir.path}/page-${_sequence++}.ppm');
    try {
      final rendered = await _withHandle(
        cancel,
        (handle) => renderPdf(
          path: path,
          jobsDir: _jobsDir,
          destination: destination.path,
          page: page,
          maxWidth: maxWidth,
          maxHeight: maxHeight,
          cancel: handle,
          engine: renderEngine(),
        ),
      );
      final image = await decodePpm(await destination.readAsBytes());
      return PageImage(
        image: image,
        pageCount: rendered.pageCount,
        text: rendered.text,
        notices: rendered.notices,
      );
    } finally {
      if (destination.existsSync()) destination.deleteSync();
    }
  }

  static Future<T> _withHandle<T>(
    ViewerCancel cancel,
    Future<T> Function(CancelHandle handle) call,
  ) async {
    final handle = CancelHandle();
    final release = cancel.onCancel(handle.cancel);
    try {
      return await call(handle);
    } finally {
      release();
      handle.dispose();
    }
  }
}

/// Decodes the render service's verified output, a binary PPM
/// (`P6\n<width> <height>\n255\n` then RGB), into an image.
///
/// Throws [FormatException] for anything else.
Future<ui.Image> decodePpm(Uint8List bytes) {
  // The header is short; the core wrote and verified it.
  final headerEnd = _headerEnd(bytes);
  final fields =
      String.fromCharCodes(bytes, 0, headerEnd).trim().split(RegExp(r'\s+'));
  if (fields.length != 4 || fields[0] != 'P6' || fields[3] != '255') {
    throw const FormatException('not a P6 image');
  }
  final width = int.tryParse(fields[1]);
  final height = int.tryParse(fields[2]);
  if (width == null || height == null || width <= 0 || height <= 0) {
    throw const FormatException('bad image size');
  }
  final pixels = width * height;
  if (bytes.length - headerEnd != pixels * 3) {
    throw const FormatException('image data does not match its size');
  }
  final rgba = Uint8List(pixels * 4);
  for (var i = 0, from = headerEnd, to = 0; i < pixels; i++) {
    rgba[to++] = bytes[from++];
    rgba[to++] = bytes[from++];
    rgba[to++] = bytes[from++];
    rgba[to++] = 0xff;
  }
  final completer = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    rgba,
    width,
    height,
    ui.PixelFormat.rgba8888,
    completer.complete,
  );
  return completer.future;
}

/// The offset just past the header's fourth field and its one whitespace
/// byte.
int _headerEnd(Uint8List bytes) {
  var fields = 0;
  var inField = false;
  final limit = bytes.length < 64 ? bytes.length : 64;
  for (var i = 0; i < limit; i++) {
    final space = bytes[i] == 0x20 || bytes[i] == 0x0a;
    if (!space) {
      inField = true;
    } else if (inField) {
      inField = false;
      if (++fields == 4) return i + 1;
    }
  }
  throw const FormatException('no image header');
}
