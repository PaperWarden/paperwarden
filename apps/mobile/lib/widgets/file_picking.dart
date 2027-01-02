import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../documents/viewer_backend.dart';
import '../library/library.dart' show paperName;
import '../screens/viewer_screen.dart'
    show documentPickerProvider, viewerBackendProvider;
import '../src/rust/api/document.dart' show RefusalReason;
import 'paper.dart';

/// Shown when no camera app can take the photo.
const noCameraMessage = 'No camera app is available. Choose an image instead.';

/// Shown when a tool can't use the PDF because it asks for a password.
const lockedFileMessage =
    'This PDF has a password. Remove it with the Password tool first.';

/// What to say about the PDFs that were not added because they ask for a
/// password.
String lockedFilesMessage(List<PickedPdf> locked) => locked.length == 1
    ? '${paperName(locked.single.name ?? 'One PDF')} has a password, so it was '
        'not added. Remove it with the Password tool first.'
    : '${locked.length} PDFs have a password, so they were not added. Remove '
        'it with the Password tool first.';

/// What to say about the files that were not added; null if all were. [full]
/// says how many fit.
String? pickedSeveralMessage(PickedSeveral picked, {required String full}) {
  if (picked.left > 0) return '$full ${picked.left} not added.';
  return switch (picked.failures) {
    [] => null,
    [final one] => pickFailureMessage(one),
    final several => "${several.length} files couldn't be added.",
  };
}

/// Asks for a file, for a tool's screen.
mixin PicksFile<T extends ConsumerStatefulWidget> on ConsumerState<T> {
  /// Whether the picker is open, so that it is not opened twice.
  var picking = false;

  /// The file the user chose, which the caller must release; null if there is
  /// none, and then a failure was already shown.
  ///
  /// Without a [picker] it is a PDF, and one that asks for a password is turned
  /// away here, before any choices are made for it, unless [lockedToo].
  Future<PickedPdf?> pickFile({
    DocumentPicker? picker,
    bool photo = false,
    bool lockedToo = false,
  }) {
    final DocumentPicker from = picker ?? ref.read(documentPickerProvider);
    return _pickWith(
      photo ? from.takePhoto : from.pick,
      photo: photo,
      unlocked: picker == null && !lockedToo,
    );
  }

  /// Whether [file] is a PDF that only opens with a password; null if the check
  /// failed.
  Future<bool?> asksForPassword(PickedPdf file) async {
    try {
      final check = await ref
          .read(viewerBackendProvider)
          .check(file.path, ViewerCancel());
      return check.refusal == RefusalReason.passwordRequired;
    } on Object {
      // Whatever is wrong with it, the tool itself says so.
      return null;
    }
  }

  /// The files the user chose, at most [limit], which the caller must release.
  /// What could not be added was already shown; [full] says how many fit.
  Future<List<PickedPdf>> pickFiles({
    DocumentPicker? picker,
    required int limit,
    required String full,
  }) async {
    if (picking) return const [];
    setState(() => picking = true);
    final DocumentPicker from = picker ?? ref.read(documentPickerProvider);
    final picked = await from.pickSeveral(limit);
    final files = <PickedPdf>[];
    final locked = <PickedPdf>[];
    for (final file in picked.files) {
      final turnedAway =
          picker == null && mounted && (await asksForPassword(file) ?? false);
      (turnedAway ? locked : files).add(file);
    }
    for (final file in mounted ? locked : picked.files) {
      file.release();
    }
    if (!mounted) return const [];
    setState(() => picking = false);
    final messages = [
      if (locked.isNotEmpty) lockedFilesMessage(locked),
      if (pickedSeveralMessage(picked, full: full) case final message?) message,
    ];
    if (messages.isNotEmpty) say(context, messages.join(' '));
    return files;
  }

  Future<PickedPdf?> _pickWith(
    Future<PickResult> Function() pick, {
    required bool photo,
    required bool unlocked,
  }) async {
    if (picking) return null;
    setState(() => picking = true);
    final result = await pick();
    final locked = unlocked &&
        mounted &&
        result is PickedPdf &&
        (await asksForPassword(result) ?? false);
    if (!mounted) {
      if (result is PickedPdf) result.release();
      return null;
    }
    setState(() => picking = false);
    switch (result) {
      case PickedPdf() when locked:
        result.release();
        say(context, lockedFileMessage);
      case PickedPdf():
        return result;
      case PickFailed(:final reason):
        say(
          context,
          photo && reason == PickFailure.unavailable
              ? noCameraMessage
              : pickFailureMessage(reason),
        );
      case PickCancelled():
        break;
    }
    return null;
  }
}
