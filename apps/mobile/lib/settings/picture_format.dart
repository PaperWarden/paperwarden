import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/convert_backend.dart';
import 'settings_backend.dart';

/// The setting that holds the picture format Convert starts with.
const pictureFormatKey = 'convert.picture-format';

/// The format Convert starts with: PNG unless the user chose JPEG.
final pictureFormatProvider =
    NotifierProvider<PictureFormatNotifier, PictureFormat>(
  PictureFormatNotifier.new,
);

class PictureFormatNotifier extends Notifier<PictureFormat> {
  @override
  PictureFormat build() {
    final stored = ref.watch(settingsProvider).read(pictureFormatKey);
    return PictureFormat.values.firstWhere(
      (format) => format.name == stored,
      orElse: () => PictureFormat.png,
    );
  }

  void select(PictureFormat format) {
    state = format;
    try {
      ref.read(settingsProvider).write(pictureFormatKey, format.name);
    } on Object {
      // Not stored: the choice still applies for this run.
    }
  }
}

extension PictureFormatLabel on PictureFormat {
  String get label => switch (this) {
        PictureFormat.png => 'PNG',
        PictureFormat.jpeg => 'JPEG',
      };
}
