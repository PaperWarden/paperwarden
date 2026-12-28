// What PaperWarden itself keeps on the device, and removing its temporary
// files (Settings, Storage).

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_picker.dart';
import '../documents/result_files.dart';
import '../documents/viewer_backend.dart';
import 'settings_backend.dart' show backupChannel;

/// How much is stored, in bytes.
class StorageUse {
  const StorageUse({required this.data, required this.temporary});

  /// Settings, history and other data kept until the user clears it.
  final int data;

  /// Private copies, unsaved results and pages, which PaperWarden removes
  /// itself when a screen closes or the app starts.
  final int temporary;

  int get total => data + temporary;
}

abstract interface class AppStorage {
  Future<StorageUse> used();

  /// Removes temporary files. Only for when no document is open.
  Future<void> clearTemporary();
}

/// The app-private directories.
class DeviceStorage implements AppStorage {
  const DeviceStorage();

  @override
  Future<StorageUse> used() async {
    final database = await backupChannel.invokeMethod<String>('databaseDir');
    final picked = await pickerChannel.invokeMethod<String>('pickedDir');
    final pickedBytes = await sizeOf(picked);
    final kept = await sizeOf(database);
    // One directory may hold the other: count nothing twice.
    final nested =
        database != null && picked != null && picked.startsWith('$database/');
    return StorageUse(
      data: nested ? kept - pickedBytes : kept,
      temporary: pickedBytes + await sizeOf(Directory.systemTemp.path),
    );
  }

  /// What `main` does at startup.
  @override
  Future<void> clearTemporary() => Future.wait([
        DocumentPicker().recover(),
        CoreViewerBackend().recover(),
        ResultFiles().recover(),
      ]);
}

/// Bytes in the files under [path]; links are not followed.
Future<int> sizeOf(String? path) async {
  if (path == null || path.isEmpty) return 0;
  var total = 0;
  try {
    final entries = Directory(path).list(recursive: true, followLinks: false);
    await for (final entry in entries) {
      if (entry is! File) continue;
      try {
        total += await entry.length();
      } on FileSystemException {
        // Removed meanwhile.
      }
    }
  } on FileSystemException {
    // No such directory: nothing is stored there.
  }
  return total;
}

final appStorageProvider = Provider<AppStorage>((ref) => const DeviceStorage());

/// The storage used, read when Settings first shows it and after clearing.
final storageUseProvider = FutureProvider.autoDispose<StorageUse>(
  (ref) => ref.watch(appStorageProvider).used(),
);
