import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../settings/settings_backend.dart';

/// The setting that holds the theme choice.
const themeKey = 'theme';

/// The user's light, dark or system theme choice, kept in the settings
/// database (#64), so it survives restarts and moves with a backup.
final themeModeProvider =
    NotifierProvider<ThemeModeNotifier, ThemeMode>(ThemeModeNotifier.new);

/// Holds the selected [ThemeMode]. Follows the system until the user picks
/// one; an unknown stored value also means the system.
class ThemeModeNotifier extends Notifier<ThemeMode> {
  @override
  ThemeMode build() {
    final stored = ref.watch(settingsProvider).read(themeKey);
    return ThemeMode.values.firstWhere(
      (mode) => mode.name == stored,
      orElse: () => ThemeMode.system,
    );
  }

  /// Switches the app to [mode] immediately and remembers it.
  void select(ThemeMode mode) {
    state = mode;
    try {
      ref.read(settingsProvider).write(themeKey, mode.name);
    } on Object {
      // Not stored: the choice still applies for this run.
    }
  }
}

/// The label shown for each [ThemeMode].
extension ThemeModeLabel on ThemeMode {
  String get label => switch (this) {
        ThemeMode.system => 'Same as phone',
        ThemeMode.light => 'Light',
        ThemeMode.dark => 'Dark',
      };
}
