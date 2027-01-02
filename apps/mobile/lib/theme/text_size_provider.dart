import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../settings/settings_backend.dart';

/// The setting that holds the text size.
const textSizeKey = 'text-size';

/// How large text is at least. The phone's own setting always counts when it
/// asks for more.
enum TextSize {
  system('Same as phone', 1),
  large('Large', 1.15),
  larger('Larger', 1.3),
  largest('Largest', 1.6);

  const TextSize(this.label, this.factor);

  final String label;
  final double factor;

  /// The scaler to use where the phone's is [system].
  TextScaler over(TextScaler system) =>
      system.scale(16) / 16 >= factor ? system : TextScaler.linear(factor);
}

/// The text size the user chose, kept with the other settings.
final textSizeProvider =
    NotifierProvider<TextSizeNotifier, TextSize>(TextSizeNotifier.new);

class TextSizeNotifier extends Notifier<TextSize> {
  @override
  TextSize build() {
    final stored = ref.watch(settingsProvider).read(textSizeKey);
    return TextSize.values.firstWhere(
      (size) => size.name == stored,
      orElse: () => TextSize.system,
    );
  }

  void select(TextSize size) {
    state = size;
    try {
      ref.read(settingsProvider).write(textSizeKey, size.name);
    } on Object {
      // Not stored: the choice still applies for this run.
    }
  }
}
