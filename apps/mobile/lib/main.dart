import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app.dart';
import 'documents/batch.dart';
import 'documents/document_picker.dart';
import 'documents/result_files.dart';
import 'documents/viewer_backend.dart';
import 'history/history.dart';
import 'legal/native_licenses.dart';
import 'library/library.dart';
import 'lock/app_lock.dart';
import 'settings/settings_backend.dart';
import 'src/rust/frb_generated.dart';

Future<void> main() async {
  // Loads the Rust core. A missing or mismatched library fails here, at
  // launch, rather than at the first document operation.
  await RustLib.init();
  WidgetsFlutterBinding.ensureInitialized();
  // The native libraries' open-source notices (THIRD_PARTY_LICENSES.md).
  registerNativeLicenses();
  // What a crash left behind: private copies of picked files (#89), job
  // workspaces and rendered pages (#90), merged PDFs not saved (#111). Done
  // before anything can be opened.
  final (settings, _) = await (
    openSettingsBackend(),
    Future.wait([
      DocumentPicker().recover(),
      CoreViewerBackend().recover(),
      ResultFiles().recover(),
    ]),
  ).wait;
  runApp(ProviderScope(
    overrides: [
      settingsProvider.overrideWithValue(settings),
      if (settings is StoreSettings)
        libraryBackendProvider.overrideWithValue(StoreLibrary(settings.store)),
      if (settings is StoreSettings)
        savedBatchesProvider.overrideWithValue(StoredBatches(settings.store)),
      if (settings is StoreSettings)
        lockBackendProvider.overrideWithValue(StoreLockBackend(settings.store)),
      // The history controls use the same database. If it could not open,
      // they show as unavailable.
      if (settings is StoreSettings)
        historyRepositoryProvider.overrideWithValue(
          StoreHistoryRepository(settings.store),
        ),
    ],
    child: const PaperWardenApp(),
  ));
}
