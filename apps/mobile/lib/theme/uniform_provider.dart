import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../settings/settings_backend.dart';
import 'palette.dart';

/// The setting that holds the chosen uniform.
const uniformKey = 'uniform';

/// The channel that changes the app icon (`MainActivity.kt`).
const appIconChannel = MethodChannel('dev.paperwarden/icon');

/// The uniform the user chose, kept with the other settings.
final uniformProvider =
    NotifierProvider<UniformNotifier, Uniform>(UniformNotifier.new);

/// Holds the chosen [Uniform]: navy until the user picks one, or for a stored
/// value this version does not know.
class UniformNotifier extends Notifier<Uniform> {
  @override
  Uniform build() {
    final stored = ref.watch(settingsProvider).read(uniformKey);
    final uniform = Uniform.values.firstWhere(
      (uniform) => uniform.name == stored,
      orElse: () => Uniform.navy,
    );
    // The setting can come from a backup; the icon follows it.
    unawaited(_wear(uniform));
    return uniform;
  }

  /// Changes the app icon to [uniform]'s.
  Future<void> _wear(Uniform uniform) async {
    try {
      await appIconChannel.invokeMethod<void>('set', uniform.name);
    } on Object {
      // No icon to change here: the colours still do.
    }
  }

  /// Dresses the app, and its icon, in [uniform] and remembers it.
  Future<void> select(Uniform uniform) async {
    state = uniform;
    try {
      ref.read(settingsProvider).write(uniformKey, uniform.name);
    } on Object {
      // Not stored: the choice still applies for this run.
    }
    await _wear(uniform);
  }
}
