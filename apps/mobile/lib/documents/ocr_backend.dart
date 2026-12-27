// What the OCR screen needs from the core (#116): recognise the text in a
// picked image through the job runner, with Tesseract in the isolated
// service, and save the text where the user chooses.
//
// The screen talks to [OcrBackend] only, so widget tests can drive every
// state without the Rust library or a device.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../settings/settings_backend.dart' show backupChannel;
import '../src/rust/api/ocr.dart';
import '../src/rust/api/probe.dart';
import 'render_service.dart';
import 'viewer_backend.dart';

export '../src/rust/api/ocr.dart' show RecognizedText;

/// Recognises and saves text. [recognize] throws [BridgeError] on failure.
abstract interface class OcrBackend {
  /// Recognises the printed text in the PNG or JPEG image at [path].
  Future<RecognizedText> recognize(String path, ViewerCancel cancel);

  /// Asks the user where to save [text] as [name]. True if saved, false if
  /// the user cancelled; throws [PlatformException] if saving failed.
  Future<bool> saveText(String text, String name);
}

/// The real backend: the Rust core, with Tesseract in the isolated service.
class CoreOcrBackend implements OcrBackend {
  CoreOcrBackend({Directory? root}) : _root = root ?? Directory.systemTemp;

  final Directory _root;

  @override
  Future<RecognizedText> recognize(String path, ViewerCancel cancel) async {
    final handle = CancelHandle();
    final release = cancel.onCancel(handle.cancel);
    try {
      return await recognizeImage(
        path: path,
        jobsDir: '${_root.path}/jobs',
        cancel: handle,
        engine: ocrInService,
      );
    } finally {
      release();
      handle.dispose();
    }
  }

  @override
  Future<bool> saveText(String text, String name) async {
    final answer = await backupChannel.invokeMethod<String>('save', {
      'bytes': Uint8List.fromList(utf8.encode(text)),
      'name': name,
      'mimeType': 'text/plain',
    });
    if (answer == 'saved') return true;
    if (answer == 'cancelled') return false;
    throw PlatformException(code: 'failed', message: answer);
  }
}
