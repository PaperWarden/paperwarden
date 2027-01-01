import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../screens/viewer_screen.dart' show documentPickerProvider;
import 'paper.dart';

/// Shown when no camera app can take the photo.
const noCameraMessage = 'No camera app is available. Choose an image instead.';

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
  Future<PickedPdf?> pickFile({DocumentPicker? picker, bool photo = false}) {
    final DocumentPicker from = picker ?? ref.read(documentPickerProvider);
    return pickWith(photo ? from.takePhoto : from.pick, photo: photo);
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
    if (!mounted) {
      for (final file in picked.files) {
        file.release();
      }
      return const [];
    }
    setState(() => picking = false);
    if (pickedSeveralMessage(picked, full: full) case final message?) {
      say(context, message);
    }
    return picked.files;
  }

  Future<PickedPdf?> pickWith(
    Future<PickResult> Function() pick, {
    bool photo = false,
  }) async {
    if (picking) return null;
    setState(() => picking = true);
    final result = await pick();
    if (!mounted) {
      if (result is PickedPdf) result.release();
      return null;
    }
    setState(() => picking = false);
    switch (result) {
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
