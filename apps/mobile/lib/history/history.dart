/// Job history controls (ADR-0006, #63): keep history or not, keep file names
/// or not, and clear it. The Rust core enforces the choices; this layer only
/// reads and changes them.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../src/rust/api/settings.dart';

export '../src/rust/api/settings.dart' show HistoryEntry;

/// The history controls and how many entries there are.
@immutable
class HistoryState {
  const HistoryState({
    required this.enabled,
    required this.fileNames,
    required this.count,
  });

  /// Whether finished jobs are recorded.
  final bool enabled;

  /// Whether entries keep the file name.
  final bool fileNames;

  /// Entries in the history.
  final int count;

  @override
  bool operator ==(Object other) =>
      other is HistoryState &&
      other.enabled == enabled &&
      other.fileNames == fileNames &&
      other.count == count;

  @override
  int get hashCode => Object.hash(enabled, fileNames, count);
}

/// Where the history controls are stored.
abstract interface class HistoryRepository {
  Future<HistoryState> load();
  Future<void> setEnabled(bool enabled);

  /// Turning names off also removes the names already saved.
  Future<void> setFileNames(bool keep);
  Future<void> clear();

  /// Records that the user saved what [tool] made as [name], as far as the
  /// controls allow.
  Future<void> recordSaved(String tool, String name);

  /// Newest first.
  Future<List<HistoryEntry>> entries();
}

/// The repository backed by the Rust core's database.
class StoreHistoryRepository implements HistoryRepository {
  StoreHistoryRepository(this._store);

  final SettingsStore _store;

  @override
  Future<HistoryState> load() async {
    final prefs = await _store.historyPrefs();
    return HistoryState(
      enabled: prefs.enabled,
      fileNames: prefs.fileNames,
      count: await _store.historyCount(),
    );
  }

  @override
  Future<void> setEnabled(bool enabled) =>
      _store.setHistoryEnabled(enabled: enabled);

  @override
  Future<void> setFileNames(bool keep) =>
      _store.setHistoryFileNames(keep: keep);

  @override
  Future<void> clear() => _store.clearHistory();

  @override
  Future<void> recordSaved(String tool, String name) =>
      _store.recordSaved(operation: tool, name: name);

  @override
  Future<List<HistoryEntry>> entries() => _store.history();
}

/// The history repository. `main` overrides it with the same local database
/// as the other settings (#64); without that, the history controls show as
/// unavailable.
final historyRepositoryProvider = Provider<HistoryRepository>(
  (ref) => throw StateError('the local database is not open'),
);

/// The current history controls.
final historyProvider =
    AsyncNotifierProvider<HistoryNotifier, HistoryState>(HistoryNotifier.new);

/// Reads and changes the history controls, reloading after each change so
/// the screen shows what the core stored.
class HistoryNotifier extends AsyncNotifier<HistoryState> {
  HistoryRepository get _repository => ref.read(historyRepositoryProvider);

  @override
  Future<HistoryState> build() => ref.watch(historyRepositoryProvider).load();

  Future<void> _change(Future<void> Function() change) async {
    state = await AsyncValue.guard(() async {
      await change();
      return _repository.load();
    });
  }

  Future<void> setEnabled(bool enabled) =>
      _change(() => _repository.setEnabled(enabled));

  Future<void> setFileNames(bool keep) =>
      _change(() => _repository.setFileNames(keep));

  Future<void> clear() => _change(_repository.clear);

  Future<void> recordSaved(String tool, String name) =>
      _change(() => _repository.recordSaved(tool, name));
}
