// Opening a PDF the user picks (#89).
//
// The platform adapter shows the system picker (Storage Access Framework on
// Android, Files on iOS) and copies the picked file's bytes into a
// destination the Rust core prepared: an empty file in a fresh workspace in
// app-private storage. The adapter reads the original and never writes it,
// and processes nothing. The core checks the copy against the job input limit
// and owns its lifetime: [PickedPdf.release] removes it, and [recover]
// removes copies a crash left behind.

import 'package:flutter/services.dart';

import '../src/rust/api/picked.dart' as rust;
import '../src/rust/api/probe.dart';

/// The channel to the platform picker (`MainActivity.kt`, `AppDelegate.swift`).
const pickerChannel = MethodChannel('dev.paperwarden/picker');

/// A private copy the Rust core prepared ([rust.PickedCopy]).
abstract interface class PrivateCopy {
  /// The empty file the platform copies into.
  String get destination;

  /// The most bytes the copy may hold.
  int get maxBytes;

  /// Checks the platform's copy and returns its size; throws [BridgeError].
  Future<int> verify();

  /// Removes the copy and its workspace.
  void close();
}

/// What picking gave.
sealed class PickResult {
  const PickResult();
}

/// A private copy of the picked PDF, until [release].
final class PickedPdf extends PickResult {
  PickedPdf._(this._copy, {required this.size, this.name});

  /// A file another screen holds and releases itself: a tool opened from a
  /// document works on that document's private copy.
  PickedPdf.borrowed(String path, {required int size, String? name})
      : this._(_Borrowed(path), size: size, name: name);

  final PrivateCopy _copy;

  /// The private copy. Only this is passed to the core; the original is
  /// never opened again.
  String get path => _copy.destination;

  /// The picked file's name, for display only. Never used as a path.
  final String? name;

  /// The copy's size in bytes.
  final int size;

  /// Removes the private copy. Call it when the document is closed.
  void release() => _copy.close();
}

/// The user closed the picker without choosing a file.
final class PickCancelled extends PickResult {
  const PickCancelled();
}

/// Why picking failed.
enum PickFailure {
  /// The file is larger than PaperWarden opens.
  tooLarge,

  /// The picked file could not be read.
  unreadable,

  /// The picker could not be shown or gave no usable answer.
  unavailable,
}

/// Picking failed; no copy is left.
final class PickFailed extends PickResult {
  const PickFailed(this.reason);

  final PickFailure reason;
}

/// What picking several files gave.
class PickedSeveral {
  const PickedSeveral({
    this.files = const [],
    this.failures = const [],
    this.left = 0,
  });

  /// Private copies the caller must release.
  final List<PickedPdf> files;

  /// Why each file that could not be copied failed.
  final List<PickFailure> failures;

  /// How many chosen files were over the limit, and not copied.
  final int left;
}

/// The types the PDF tools pick.
const pdfTypes = ['application/pdf'];

/// The types OCR reads (#116): decoded in Rust, never by a C codec.
const imageTypes = ['image/png', 'image/jpeg'];

/// Picks a file of [types] (a PDF by default) into app-private storage.
class DocumentPicker {
  DocumentPicker({
    Future<PrivateCopy> Function(String pickedDir)? prepare,
    Future<int> Function(String pickedDir)? recover,
    this.types = pdfTypes,
  })  : _prepare = prepare ?? _prepareInCore,
        _recover = recover ?? _recoverInCore;

  /// MIME types the system picker offers: a hint only, since the core
  /// checks what each file is.
  final List<String> types;

  final Future<PrivateCopy> Function(String pickedDir) _prepare;
  final Future<int> Function(String pickedDir) _recover;

  /// Shows the system picker and copies the chosen PDF into app-private
  /// storage. The caller must [PickedPdf.release] a [PickedPdf].
  Future<PickResult> pick() => _withCopy('pickPdf');

  /// Copies the remembered file at [address] (ADR-0009) into app-private
  /// storage again, like a picked one. The caller must [PickedPdf.release] a
  /// [PickedPdf].
  Future<PickResult> openKept(String address) =>
      _withCopy('openKept', address: address);

  /// Shows the system picker for several files and copies at most [limit] of
  /// them into app-private storage, each like [pick] does. Nothing is chosen
  /// if the user cancels.
  Future<PickedSeveral> pickSeveral(int limit) async {
    const unavailable = PickedSeveral(failures: [PickFailure.unavailable]);
    final copies = <PrivateCopy>[];
    final files = <PickedPdf>[];
    try {
      final dir = await _pickedDir();
      for (var i = 0; i < limit; i++) {
        copies.add(await _prepare(dir));
      }
      if (copies.isEmpty) return const PickedSeveral();
      final answer = await pickerChannel.invokeMapMethod<String, Object?>(
        'pickPdfs',
        {
          'destinations': [for (final copy in copies) copy.destination],
          'maxBytes': copies.first.maxBytes,
          'mimeTypes': types,
        },
      );
      if (answer?['result'] == 'cancelled') return const PickedSeveral();
      final answers = answer?['files'];
      if (answers is! List || answers.length > copies.length) {
        return unavailable;
      }
      final failures = <PickFailure>[];
      for (final (index, one) in answers.indexed) {
        switch (await _picked(copies[index], one)) {
          case final PickedPdf file:
            files.add(file);
          case PickFailed(:final reason):
            failures.add(reason);
          case PickCancelled():
            break;
        }
      }
      final left = answer?['left'];
      return PickedSeveral(
        files: files,
        failures: failures,
        left: left is int ? left : 0,
      );
    } on Object {
      files.clear();
      return unavailable;
    } finally {
      for (final copy in copies) {
        if (!files.any((file) => identical(file._copy, copy))) copy.close();
      }
    }
  }

  Future<PickResult> _withCopy(String method, {String? address}) async {
    final PrivateCopy copy;
    try {
      copy = await _prepare(await _pickedDir());
    } on Object {
      return const PickFailed(PickFailure.unavailable);
    }
    var keep = false;
    try {
      final result = await _copyInto(copy, method, address);
      keep = result is PickedPdf;
      return result;
    } finally {
      if (!keep) copy.close();
    }
  }

  /// Asks the system camera app for a photo (#117) and copies it into
  /// app-private storage, like a picked file: the same private copy, limit
  /// and check. PaperWarden holds no camera permission; the camera app
  /// writes the photo through a one-time grant. The caller must
  /// [PickedPdf.release] a [PickedPdf].
  Future<PickResult> takePhoto() => _withCopy('capturePhoto');

  /// Removes copies left by a crash and returns how many. Run at startup,
  /// before [pick]. A copy that cannot be removed now is retried next time.
  Future<int> recover() async {
    try {
      return await _recover(await _pickedDir());
    } on Object {
      return 0;
    }
  }

  Future<PickResult> _copyInto(
    PrivateCopy copy,
    String method,
    String? address,
  ) async {
    final Object? answer;
    try {
      answer = await pickerChannel.invokeMethod<Object?>(method, {
        'destination': copy.destination,
        'maxBytes': copy.maxBytes,
        if (method == 'pickPdf') 'mimeTypes': types,
        if (address != null) 'address': address,
      });
    } on Object {
      return const PickFailed(PickFailure.unavailable);
    }
    return _picked(copy, answer);
  }

  /// Checks what the platform says about [copy].
  Future<PickResult> _picked(PrivateCopy copy, Object? answer) async {
    if (answer is! Map) return const PickFailed(PickFailure.unavailable);
    switch (answer['result']) {
      case 'picked':
        break;
      case 'cancelled':
        return const PickCancelled();
      case 'tooLarge':
        return const PickFailed(PickFailure.tooLarge);
      case 'unreadable':
        return const PickFailed(PickFailure.unreadable);
      default:
        return const PickFailed(PickFailure.unavailable);
    }
    final int size;
    try {
      size = await copy.verify();
    } on BridgeError catch (error) {
      return PickFailed(switch (error.kind) {
        BridgeErrorKind.refused => PickFailure.tooLarge,
        _ => PickFailure.unreadable,
      });
    }
    final name = answer['name'];
    return PickedPdf._(copy, size: size, name: name is String ? name : null);
  }

  static Future<String> _pickedDir() async {
    final dir = await pickerChannel.invokeMethod<String>('pickedDir');
    if (dir == null || dir.isEmpty) {
      throw const FormatException('no private directory');
    }
    return dir;
  }

  static Future<PrivateCopy> _prepareInCore(String pickedDir) async =>
      _RustCopy(await rust.preparePickedCopy(pickedDir: pickedDir));

  static Future<int> _recoverInCore(String pickedDir) =>
      rust.recoverPickedCopies(pickedDir: pickedDir);
}

class _Borrowed implements PrivateCopy {
  const _Borrowed(this.destination);

  @override
  final String destination;

  @override
  int get maxBytes => 0;

  @override
  Future<int> verify() => throw UnsupportedError('already checked');

  @override
  void close() {}
}

class _RustCopy implements PrivateCopy {
  _RustCopy(this._copy);

  final rust.PickedCopy _copy;

  @override
  String get destination => _copy.destination();

  @override
  int get maxBytes => _copy.maxBytes().toInt();

  @override
  Future<int> verify() async => (await _copy.verify()).toInt();

  @override
  void close() {
    if (_copy.isDisposed) return;
    _copy.close();
    _copy.dispose();
  }
}
