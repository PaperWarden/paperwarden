// The documents PaperWarden remembers (ADR-0009): references to PDFs the
// user opened or saved, never copies of them. The Rust store keeps the list;
// Android keeps read access to each file (`KeptFiles.kt`), which the user can
// take away at any time.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../history/history.dart';
import '../src/rust/api/settings.dart';

export '../src/rust/api/settings.dart' show LibraryDocument, LibrarySource;

/// The channel to `KeptFiles.kt`.
const libraryChannel = MethodChannel('dev.paperwarden/library');

/// What "Put on guard" did to a copy.
typedef Protection = ({int blackedOut, bool cleaned, bool locked});

/// A file's name as the app shows it. Everything in the library is a PDF, so
/// the ending says nothing.
String paperName(String name) {
  final short = name.toLowerCase().endsWith('.pdf')
      ? name.substring(0, name.length - 4).trim()
      : name;
  return short.isEmpty ? name : short;
}

abstract interface class LibraryBackend {
  Future<bool> enabled();

  /// Turning it off forgets every document. The files themselves stay.
  Future<void> setEnabled(bool enabled);

  /// Last used first.
  Future<List<LibraryDocument>> documents();

  /// Remembers the file the user picked or saved last, as [name] if the
  /// system gives none. Does nothing if remembering is off or the file's
  /// provider offers no lasting access.
  /// [done] is what was done to a guarded copy.
  Future<void> rememberLast(
    String name,
    LibrarySource source, {
    Protection? done,
  });

  /// Notes that [document] was opened again.
  Future<void> used(LibraryDocument document);

  /// Puts a document in [folder], or takes it out with null.
  Future<void> move(LibraryDocument document, String? folder);

  Future<void> forget(LibraryDocument document);
}

/// The Rust store and `KeptFiles.kt`.
class StoreLibrary implements LibraryBackend {
  StoreLibrary(this._store);

  final SettingsStore _store;

  @override
  Future<bool> enabled() => _store.libraryEnabled();

  @override
  Future<void> setEnabled(bool enabled) async =>
      _release(await _store.setLibraryEnabled(enabled: enabled));

  @override
  Future<List<LibraryDocument>> documents() => _store.library_();

  @override
  Future<void> rememberLast(
    String name,
    LibrarySource source, {
    Protection? done,
  }) async {
    if (!await _store.libraryEnabled()) return;
    final kept =
        await libraryChannel.invokeMapMethod<String, String?>('keepLast');
    final address = kept?['address'];
    if (address == null) return;
    await _remember(address, kept?['name'] ?? name, source);
    if (done == null) return;
    await _store.noteProtection(
      address: address,
      blackedOut: done.blackedOut,
      cleaned: done.cleaned,
      locked: done.locked,
    );
  }

  @override
  Future<void> used(LibraryDocument document) =>
      _remember(document.address, document.name, document.source);

  Future<void> _remember(
    String address,
    String name,
    LibrarySource source,
  ) async {
    try {
      await _release(await _store.rememberDocument(
        address: address,
        name: name,
        source: source,
      ));
    } on Object {
      // Not remembered, so no access is kept either.
      await _release([address]);
      rethrow;
    }
  }

  @override
  Future<void> move(LibraryDocument document, String? folder) =>
      _store.moveDocument(id: document.id, folder: folder);

  @override
  Future<void> forget(LibraryDocument document) async {
    final address = await _store.forgetDocument(id: document.id);
    if (address != null) await _release([address]);
  }

  Future<void> _release(List<String> addresses) async {
    if (addresses.isEmpty) return;
    await libraryChannel.invokeMethod<void>('forget', {'addresses': addresses});
  }
}

/// The library's store. `main` overrides it with the local database; null
/// means there is none, and nothing is remembered.
final libraryBackendProvider = Provider<LibraryBackend?>((ref) => null);

@immutable
class LibraryState {
  const LibraryState({this.enabled = false, this.documents = const []});

  final bool enabled;
  final List<LibraryDocument> documents;

  /// Folder names in alphabetical order, with how many documents each has.
  Map<String, int> get folders {
    final counts = <String, int>{};
    for (final document in documents) {
      final folder = document.folder;
      if (folder != null) counts[folder] = (counts[folder] ?? 0) + 1;
    }
    final names = counts.keys.toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    return {for (final name in names) name: counts[name]!};
  }
}

final libraryProvider =
    AsyncNotifierProvider<LibraryNotifier, LibraryState>(LibraryNotifier.new);

class LibraryNotifier extends AsyncNotifier<LibraryState> {
  LibraryBackend? get _backend => ref.read(libraryBackendProvider);

  @override
  Future<LibraryState> build() => _load(ref.watch(libraryBackendProvider));

  Future<LibraryState> _load(LibraryBackend? backend) async => backend == null
      ? const LibraryState()
      : LibraryState(
          enabled: await backend.enabled(),
          documents: await backend.documents(),
        );

  /// Makes [change], then reads the list again whether it worked or not.
  Future<void> _change(
    Future<void> Function(LibraryBackend backend) change,
  ) async {
    final backend = _backend;
    if (backend == null) return;
    try {
      await change(backend);
    } finally {
      state = await AsyncValue.guard(() => _load(backend));
    }
  }

  Future<void> setEnabled(bool enabled) =>
      _change((backend) => backend.setEnabled(enabled));

  /// Remembering is a convenience: failing at it is never an error to show.
  Future<void> rememberLast(
    String name,
    LibrarySource source, {
    Protection? done,
  }) async {
    try {
      await _change(
          (backend) => backend.rememberLast(name, source, done: done));
    } on Object {
      // Not remembered.
    }
  }

  Future<void> used(LibraryDocument document) async {
    try {
      await _change((backend) => backend.used(document));
    } on Object {
      // Its place in the list stays as it was.
    }
  }

  Future<void> move(LibraryDocument document, String? folder) =>
      _change((backend) => backend.move(document, folder));

  Future<void> forget(LibraryDocument document) =>
      _change((backend) => backend.forget(document));
}

/// Notes that the user saved what [tool] made as [name]: in the job history,
/// and, for a PDF, in the library. Both follow the user's settings.
void noteSaved(
  WidgetRef ref,
  String tool,
  String name, {
  LibrarySource source = LibrarySource.made,
  Protection? done,
  bool pdf = true,
}) {
  if (!ref.context.mounted) return;
  ref.read(historyProvider.notifier).recordSaved(tool, name).ignore();
  if (pdf) {
    ref
        .read(libraryProvider.notifier)
        .rememberLast(name, source, done: done)
        .ignore();
  }
}
