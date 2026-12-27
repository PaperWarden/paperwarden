// What the Convert screen needs from the core (#126): PDF pages drawn as
// pictures or read as text in the isolated render service, and pictures
// written in another format in the isolated image service; then saving.
//
// The screen talks to [ConvertBackend] only, so widget tests can drive every
// state without the Rust library or a device.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../settings/settings_backend.dart' show backupChannel;
import '../src/rust/api/convert.dart' as bridge;
import '../src/rust/api/convert.dart' show PictureFormat;
import '../src/rust/api/probe.dart';
import '../src/rust/api/render.dart';
import 'render_service.dart';
import 'result_files.dart';
import 'viewer_backend.dart';

export '../src/rust/api/convert.dart' show PictureFormat;
export 'result_files.dart' show ResultPdf;

/// A page's text, and how many pages the document has.
typedef PageText = ({int pageCount, String text});

/// Converts files, and saves what it made. Calls that run a job throw
/// [BridgeError] on failure.
abstract interface class ConvertBackend {
  /// The text of [page] (from 1) of the PDF at [path], as PDFium reads it.
  Future<PageText> pageText(String path, int page, ViewerCancel cancel);

  /// [page] (from 1) of the PDF at [path] drawn no larger than [longSide]
  /// pixels a side, as a [format] file. Also tells how many pages there are.
  Future<({int pageCount, ResultPdf picture})> pagePicture(
    String path,
    int page,
    int longSide,
    PictureFormat format,
    ViewerCancel cancel,
  );

  /// The PNG or JPEG at [path] as a [format] file, no side longer than
  /// [maxSide] pixels (0: as it is).
  Future<ResultPdf> convertImage(
    String path,
    PictureFormat format,
    int maxSide,
    ViewerCancel cancel,
  );

  /// Writes [text] to a new file, to save or discard like any result.
  Future<ResultPdf> textFile(String text);

  /// Asks the user where to save [file] as [name]. True if saved, false if
  /// the user cancelled; throws [PlatformException] if saving failed.
  Future<bool> save(ResultPdf file, String name, String mimeType);

  /// Asks the user for a folder and saves each of [files] in it under its
  /// name. The count saved, or null if the user cancelled; throws
  /// [SaveAllFailed] if saving stopped part way.
  Future<int?> saveAll(
    List<({ResultPdf file, String name})> files,
    String mimeType,
  );

  /// Deletes [file].
  void discard(ResultPdf file);
}

/// Saving into a folder stopped after [saved] files.
class SaveAllFailed implements Exception {
  const SaveAllFailed(this.saved);
  final int saved;
}

/// The MIME type of a [format] file.
String mimeTypeOf(PictureFormat format) => switch (format) {
      PictureFormat.png => 'image/png',
      PictureFormat.jpeg => 'image/jpeg',
    };

/// The file extension of a [format] file, without the dot.
String extensionOf(PictureFormat format) => switch (format) {
      PictureFormat.png => 'png',
      PictureFormat.jpeg => 'jpg',
    };

/// The render box for text alone: the page is drawn, but tiny.
const _textBox = 16;

/// The real backend: the Rust core, with PDFium and the image decoders in
/// the isolated service.
class CoreConvertBackend implements ConvertBackend {
  CoreConvertBackend({ResultFiles? files}) : _files = files ?? ResultFiles();

  final ResultFiles _files;

  Future<T> _withHandle<T>(
    ViewerCancel cancel,
    Future<T> Function(CancelHandle) job,
  ) async {
    final handle = CancelHandle();
    final release = cancel.onCancel(handle.cancel);
    try {
      return await job(handle);
    } finally {
      release();
      handle.dispose();
    }
  }

  Future<RenderedPdf> _render(
    String path,
    int page,
    int box,
    File destination,
    ViewerCancel cancel,
  ) =>
      _withHandle(
        cancel,
        (handle) => renderPdf(
          path: path,
          jobsDir: _files.jobsDir,
          destination: destination.path,
          page: page - 1,
          maxWidth: box,
          maxHeight: box,
          cancel: handle,
          engine: renderInService,
        ),
      );

  @override
  Future<PageText> pageText(String path, int page, ViewerCancel cancel) async {
    final drawn = await _files.next('convert-text');
    try {
      final rendered = await _render(path, page, _textBox, drawn, cancel);
      return (pageCount: rendered.pageCount, text: rendered.text);
    } finally {
      if (drawn.existsSync()) drawn.deleteSync();
    }
  }

  @override
  Future<({int pageCount, ResultPdf picture})> pagePicture(
    String path,
    int page,
    int longSide,
    PictureFormat format,
    ViewerCancel cancel,
  ) async {
    final drawn = await _files.next('convert-page');
    final picture = await _files.next('convert-picture');
    try {
      final rendered = await _render(path, page, longSide, drawn, cancel);
      final bytes = await bridge.pagePicture(
        ppm: drawn.path,
        destination: picture.path,
        format: format,
      );
      return (
        pageCount: rendered.pageCount,
        picture: ResultPdf(path: picture.path, bytes: bytes.toInt()),
      );
    } on Object {
      if (picture.existsSync()) picture.deleteSync();
      rethrow;
    } finally {
      if (drawn.existsSync()) drawn.deleteSync();
    }
  }

  @override
  Future<ResultPdf> convertImage(
    String path,
    PictureFormat format,
    int maxSide,
    ViewerCancel cancel,
  ) async {
    final destination = await _files.next('convert-image');
    try {
      final converted = await _withHandle(
        cancel,
        (handle) => bridge.convertImage(
          path: path,
          jobsDir: _files.jobsDir,
          destination: destination.path,
          format: format,
          maxSide: maxSide,
          cancel: handle,
          engine: scanInService,
        ),
      );
      return ResultPdf(path: destination.path, bytes: converted.bytes.toInt());
    } on Object {
      if (destination.existsSync()) destination.deleteSync();
      rethrow;
    }
  }

  @override
  Future<ResultPdf> textFile(String text) async {
    final file = await _files.next('convert-text');
    final bytes = utf8.encode(text);
    await file.writeAsBytes(bytes, flush: true);
    return ResultPdf(path: file.path, bytes: bytes.length);
  }

  @override
  Future<bool> save(ResultPdf file, String name, String mimeType) async {
    final answer = await backupChannel.invokeMethod<String>('save', {
      'path': file.path,
      'name': name,
      'mimeType': mimeType,
    });
    if (answer == 'saved') return true;
    if (answer == 'cancelled') return false;
    throw PlatformException(code: 'failed', message: answer);
  }

  @override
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

  @override
  void discard(ResultPdf file) => _files.discard(file);
}
