import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app.dart';
import 'documents/document_picker.dart';
import 'documents/viewer_backend.dart';
import 'src/rust/frb_generated.dart';

Future<void> main() async {
  // Loads the Rust core. A missing or mismatched library fails here, at
  // launch, rather than at the first document operation.
  await RustLib.init();
  WidgetsFlutterBinding.ensureInitialized();
  // What a crash left behind: private copies of picked files (#89), job
  // workspaces and rendered pages (#90). Done before anything can be opened.
  await Future.wait([
    DocumentPicker().recover(),
    CoreViewerBackend().recover(),
  ]);
  runApp(const ProviderScope(child: PaperWardenApp()));
}
