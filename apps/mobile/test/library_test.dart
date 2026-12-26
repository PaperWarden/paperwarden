import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/history/history.dart';
import 'package:paperwarden/library/document_list.dart';
import 'package:paperwarden/library/library.dart';
import 'package:paperwarden/screens/files_screen.dart';
import 'package:paperwarden/screens/history_screen.dart';
import 'package:paperwarden/screens/home_screen.dart';
import 'package:paperwarden/screens/settings_screen.dart';
import 'package:paperwarden/screens/viewer_screen.dart';
import 'package:paperwarden/theme/app_theme.dart';
import 'package:paperwarden/widgets/grouped_list.dart';

import 'history_settings_test.dart' show FakeHistory;

LibraryDocument _document(
  int id,
  String name, {
  LibrarySource source = LibrarySource.opened,
  String? folder,
}) =>
    LibraryDocument(
      id: id,
      address: 'content://docs/$id',
      name: name,
      source: source,
      folder: folder,
      usedAt: 0,
    );

class FakeLibrary implements LibraryBackend {
  FakeLibrary(this.list, {this.on = true});

  List<LibraryDocument> list;
  bool on;
  bool full = false;
  final calls = <String>[];

  @override
  Future<bool> enabled() async => on;

  @override
  Future<void> setEnabled(bool enabled) async {
    calls.add('enabled=$enabled');
    on = enabled;
    if (!enabled) list = [];
  }

  @override
  Future<List<LibraryDocument>> documents() async => list;

  @override
  Future<void> rememberLast(String name, LibrarySource source) async =>
      calls.add('remember $name ${source.name}');

  @override
  Future<void> used(LibraryDocument document) async =>
      calls.add('used ${document.id}');

  @override
  Future<void> move(LibraryDocument document, String? folder) async {
    if (full) throw StateError('full');
    calls.add('move ${document.id} $folder');
    list = [
      for (final old in list)
        if (old.id == document.id)
          _document(old.id, old.name, source: old.source, folder: folder)
        else
          old,
    ];
  }

  @override
  Future<void> forget(LibraryDocument document) async {
    calls.add('forget ${document.id}');
    list = [
      for (final old in list)
        if (old.id != document.id) old,
    ];
  }
}

/// A picker whose remembered files can no longer be read.
class GonePicker extends DocumentPicker {
  final opened = <String>[];

  @override
  Future<PickResult> openKept(String address) async {
    opened.add(address);
    return const PickFailed(PickFailure.unreadable);
  }
}

final _three = [
  _document(1, 'Rent contract.pdf', folder: 'Home'),
  _document(2, 'Signed offer.pdf', source: LibrarySource.made),
  _document(3, 'Scan 12.pdf', source: LibrarySource.scanned),
];

Future<void> _pump(
  WidgetTester tester,
  Widget screen,
  LibraryBackend? library, {
  DocumentPicker? picker,
  HistoryRepository? history,
}) async {
  tester.view.physicalSize = const Size(800, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(
    overrides: [
      libraryBackendProvider.overrideWithValue(library),
      if (picker != null) documentPickerProvider.overrideWithValue(picker),
      historyRepositoryProvider.overrideWithValue(history ?? FakeHistory()),
    ],
    child: MaterialApp(
      theme: AppTheme.light(),
      home: Scaffold(body: screen),
    ),
  ));
  await tester.pumpAndSettle();
}

Future<void> _menu(WidgetTester tester, String name, String action) async {
  await tester.tap(find.byTooltip('More for $name'));
  await tester.pumpAndSettle();
  await tester.tap(find.text(action));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Files lists folders and files, and filters by source',
      (tester) async {
    await _pump(tester, const FilesScreen(), FakeLibrary(_three));

    expect(find.widgetWithText(ListRow, 'Home'), findsOneWidget);
    for (final document in _three) {
      expect(find.text(document.name), findsOneWidget);
    }

    await tester.tap(find.widgetWithText(ChoiceChip, 'Scans'));
    await tester.pumpAndSettle();
    expect(find.text('Scan 12.pdf'), findsOneWidget);
    expect(find.text('Rent contract.pdf'), findsNothing);
  });

  testWidgets('search matches every word in names and folders', (tester) async {
    await _pump(tester, const FilesScreen(), FakeLibrary(_three));

    await tester.enterText(find.byType(TextField), ' home  RENT ');
    await tester.pumpAndSettle();
    expect(find.text('Results'), findsOneWidget);
    expect(find.text('Rent contract.pdf'), findsOneWidget);
    expect(find.text('Signed offer.pdf'), findsNothing);

    await tester.enterText(find.byType(TextField), 'nothing like it');
    await tester.pumpAndSettle();
    expect(find.text('No matching files'), findsOneWidget);
  });

  testWidgets('a file goes into a new folder, and out again', (tester) async {
    final library = FakeLibrary(_three);
    await _pump(tester, const FilesScreen(), library);

    await _menu(tester, 'Signed offer.pdf', 'Move to folder');
    expect(find.text('Home').last, findsOneWidget);
    await tester.enterText(find.byType(TextField).last, 'Work');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, 'Move'));
    await tester.pumpAndSettle();
    expect(library.calls, ['move 2 Work']);
    await tester.tap(find.widgetWithText(ListRow, 'Work'));
    await tester.pumpAndSettle();
    expect(find.byType(FolderScreen), findsOneWidget);

    await _menu(tester, 'Signed offer.pdf', 'Take out of Work');
    expect(library.calls.last, 'move 2 null');
    expect(find.textContaining('This folder is empty'), findsOneWidget);
  });

  testWidgets('a full folder list says so', (tester) async {
    await _pump(
      tester,
      const FilesScreen(),
      FakeLibrary(_three)..full = true,
    );
    await _menu(tester, 'Signed offer.pdf', 'Move to folder');
    await tester.tap(find.widgetWithText(ListTile, 'Home').last);
    await tester.pumpAndSettle();
    expect(find.textContaining("Couldn't move it"), findsOneWidget);
  });

  testWidgets('a file that is gone can be removed from the list',
      (tester) async {
    final library = FakeLibrary(_three);
    final picker = GonePicker();
    await _pump(tester, const FilesScreen(), library, picker: picker);

    await tester.tap(find.text('Scan 12.pdf'));
    await tester.pumpAndSettle();
    expect(picker.opened, ['content://docs/3']);
    expect(find.text("This file can't be opened"), findsOneWidget);
    await tester.tap(find.text('Remove from list'));
    await tester.pumpAndSettle();
    expect(library.calls, ['forget 3']);
    expect(find.text('Scan 12.pdf'), findsNothing);
  });

  testWidgets('Home shows the last few', (tester) async {
    await _pump(
      tester,
      const HomeScreen(),
      FakeLibrary([for (var n = 1; n < 9; n++) _document(n, 'File $n.pdf')]),
    );
    expect(find.text('File $recentOnHome.pdf'), findsOneWidget);
    expect(find.text('File ${recentOnHome + 1}.pdf'), findsNothing);
  });

  for (final (name, screen) in const [
    ('Files', FilesScreen()),
    ('Home', HomeScreen()),
  ]) {
    testWidgets('turned off, $name says so and where to turn it on',
        (tester) async {
      await _pump(tester, screen, FakeLibrary([], on: false));
      expect(find.textContaining('is not remembering files'), findsOneWidget);
      expect(find.textContaining('You can turn that on in Settings'),
          findsOneWidget);
    });
  }

  testWidgets('it is turned on in Settings', (tester) async {
    final library = FakeLibrary([], on: false);
    await _pump(tester, const SettingsScreen(), library);
    final row = find.widgetWithText(ListRow, 'Remember files');
    final toggle = find.descendant(of: row, matching: find.byType(Switch));
    expect(tester.widget<Switch>(toggle).value, isFalse);

    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(library.calls, ['enabled=true']);
    expect(tester.widget<Switch>(toggle).value, isTrue);
  });

  testWidgets('turning it off asks first, then forgets', (tester) async {
    final library = FakeLibrary(_three);
    await _pump(tester, const SettingsScreen(), library);

    await tester.tap(find.widgetWithText(ListRow, 'Remember files'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(library.calls, isEmpty);

    await tester.tap(find.widgetWithText(ListRow, 'Remember files'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Forget'));
    await tester.pumpAndSettle();
    expect(library.calls, ['enabled=false']);
  });

  testWidgets('a saved result reaches the history and the library',
      (tester) async {
    final library = FakeLibrary([]);
    final history = FakeHistory(count: 0);
    late WidgetRef saved;
    await _pump(
      tester,
      Consumer(builder: (_, ref, __) {
        saved = ref;
        return const HistoryScreen();
      }),
      library,
      history: history,
    );
    expect(find.text('No entries'), findsOneWidget);

    noteSaved(saved, 'Merge PDFs', 'Merged.pdf');
    noteSaved(saved, 'Convert', 'Text.txt', pdf: false);
    await tester.pumpAndSettle();

    expect(library.calls, ['remember Merged.pdf made']);
    expect(find.text('Merge PDFs'), findsOneWidget);
    expect(find.text('Text.txt'), findsOneWidget);
  });

  test('days are named', () {
    final now = DateTime(2026, 3, 1, 0, 5);
    int at(DateTime time) => time.millisecondsSinceEpoch ~/ 1000;
    expect(dayLabel(at(now), now), 'Today');
    expect(dayLabel(at(DateTime(2026, 2, 28, 23, 59)), now), 'Yesterday');
    expect(dayLabel(at(DateTime(2025, 12, 3)), now), '3 Dec 2025');
  });

  test('a remembered file is copied like a picked one', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(pickerChannel, (call) async {
      calls.add(call);
      return call.method == 'pickedDir'
          ? '/data/picked'
          : {'result': 'unreadable'};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(pickerChannel, null));
    final copy = _Copy();

    final result = await DocumentPicker(prepare: (_) async => copy)
        .openKept('content://docs/1');

    expect((result as PickFailed).reason, PickFailure.unreadable);
    expect(calls.last.method, 'openKept');
    expect(calls.last.arguments, {
      'destination': copy.destination,
      'maxBytes': copy.maxBytes,
      'address': 'content://docs/1',
    });
    expect(copy.closed, isTrue);
  });
}

class _Copy implements PrivateCopy {
  bool closed = false;

  @override
  String get destination => '/data/picked/pw-open-1/input/document.pdf';
  @override
  int get maxBytes => 7;
  @override
  Future<int> verify() async => 1;
  @override
  void close() => closed = true;
}
