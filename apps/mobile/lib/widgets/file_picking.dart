import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../screens/viewer_screen.dart' show documentPickerProvider;
import 'paper.dart';

/// Shown when no camera app can take the photo.
const noCameraMessage = 'No camera app is available. Choose an image instead.';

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
