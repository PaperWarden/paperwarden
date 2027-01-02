import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'settings_backend.dart';

/// The setting that holds whether a tool opens on its own page.
const toolPagesKey = 'tools.pages';

/// Whether a tool opens on its page, which says what it does. Without it the
/// tool asks for a file, or opens the camera, at once.
final toolPagesProvider =
    NotifierProvider<ToolPagesNotifier, bool>(ToolPagesNotifier.new);

class ToolPagesNotifier extends Notifier<bool> {
  @override
  bool build() => ref.watch(settingsProvider).read(toolPagesKey) != 'off';

  void select(bool on) {
    state = on;
    try {
      ref.read(settingsProvider).write(toolPagesKey, on ? 'on' : 'off');
    } on Object {
      // Not stored: the choice still applies for this run.
    }
  }
}
