import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/history/history.dart';
import 'package:paperwarden/library/document_list.dart';
import 'package:paperwarden/library/library.dart';
import 'package:paperwarden/screens/all_papers_screen.dart';
import 'package:paperwarden/screens/history_screen.dart';
import 'package:paperwarden/screens/settings_screen.dart';
import 'package:paperwarden/screens/tools_screen.dart';
import 'package:paperwarden/screens/viewer_screen.dart';
import 'package:paperwarden/theme/app_theme.dart';
import 'package:paperwarden/screens/papers_screen.dart';
import 'package:paperwarden/widgets/first_page.dart';
import 'package:paperwarden/widgets/jacket.dart';
import 'package:paperwarden/widgets/paper.dart';

import 'history_settings_test.dart' show FakeHistory;
import 'jacket_helpers.dart';

LibraryDocument _document(
  int id,
  String name, {
  LibrarySource source = LibrarySource.opened,
  String? folder,
  Protection done = (blackedOut: 0, cleaned: false, locked: false),
}) =>
    LibraryDocument(
      id: id,
      address: 'content://docs/$id',
      name: name,
      source: source,
      folder: folder,
      usedAt: 0,
      blackedOut: done.blackedOut,
      cleaned: done.cleaned,
      locked: done.locked,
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
  Future<void> rememberLast(
    String name,
    LibrarySource source, {
    Protection? done,
  }) async =>
      calls.add(
        'remember $name ${source.name}'
        "${done == null ? '' : ' ${done.blackedOut}'}",
      );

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
    await _pump(tester, const AllPapersScreen(), FakeLibrary(_three));

    expect(find.textContaining('Home'), findsOneWidget);
    for (final document in _three) {
      expect(find.text(paperName(document.name)), findsOneWidget);
    }

    await tester.tap(find.text('Scans'));
    await tester.pumpAndSettle();
    expect(find.text('Scan 12'), findsOneWidget);
    expect(find.text('Rent contract'), findsNothing);
  });

  testWidgets('a paper that is gone says so on Papers', (tester) async {
    await _pump(
      tester,
      const PapersScreen(),
      FakeLibrary(_three),
      picker: GonePicker(),
    );
    expect(find.text(unreadablePaper), findsOneWidget);
  });

  testWidgets('search matches every word in names and folders', (tester) async {
    await _pump(tester, const AllPapersScreen(), FakeLibrary(_three));

    await tester.enterText(find.byType(TextField), ' home  RENT ');
    await tester.pumpAndSettle();
    expect(find.text('Rent contract'), findsOneWidget);
    expect(find.text('Signed offer'), findsNothing);

    await tester.enterText(find.byType(TextField), 'nothing like it');
    await tester.pumpAndSettle();
    expect(
      find.text('No paper is called “nothing like it”'),
      findsOneWidget,
    );
    await tester.tap(find.text('Clear search'));
    await tester.pumpAndSettle();
    expect(find.byType(DocumentRow), findsNWidgets(3));
  });

  testWidgets('a file goes into a new folder, and out again', (tester) async {
    final library = FakeLibrary(_three);
    await _pump(tester, const AllPapersScreen(), library);

    await _menu(tester, 'Signed offer', 'Move to folder');
    expect(find.text('Home').last, findsOneWidget);
    await tester.enterText(find.byType(TextField).last, 'Work');
    await tester.pumpAndSettle();
    await press(tester, 'Move');
    expect(library.calls, ['move 2 Work']);
    await tester.tap(find.text('Folders'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(PaperRow, 'Work'));
    await tester.pumpAndSettle();
    expect(find.byType(FolderScreen), findsOneWidget);

    await _menu(tester, 'Signed offer', 'Take out of Work');
    expect(library.calls.last, 'move 2 null');
    expect(find.textContaining('This folder is empty'), findsOneWidget);
  });

  testWidgets('a full folder list says so', (tester) async {
    await _pump(
      tester,
      const AllPapersScreen(),
      FakeLibrary(_three)..full = true,
    );
    await _menu(tester, 'Signed offer', 'Move to folder');
    await tester.tap(find.widgetWithText(PaperRow, 'Home'));
    await tester.pumpAndSettle();
    expect(find.textContaining("Couldn't move it"), findsOneWidget);
  });

  testWidgets('a file that is gone can be removed from the list',
      (tester) async {
    final library = FakeLibrary(_three);
    final picker = GonePicker();
    await _pump(tester, const AllPapersScreen(), library, picker: picker);

    await tester.tap(find.text('Scan 12'));
    await tester.pumpAndSettle();
    expect(picker.opened, contains('content://docs/3'));
    expect(find.text("This file can't be opened"), findsOneWidget);
    await press(tester, 'Remove from list');
    expect(library.calls, ['forget 3']);
    expect(find.text('Scan 12'), findsNothing);
  });

  testWidgets('Papers shows the last one large and a few before it',
      (tester) async {
    await _pump(
      tester,
      const PapersScreen(),
      FakeLibrary([for (var n = 1; n < 9; n++) _document(n, 'File $n.pdf')]),
    );
    final pages = [
      for (final page in tester.widgetList<DressedPage>(
        find.byType(DressedPage),
      ))
        page.width,
    ];
    expect(pages, hasLength(recentPapers + 1));
    expect(pages.first, greaterThan(pages[1] * 2));
    for (var n = 1; n <= recentPapers + 1; n++) {
      expect(find.text('File $n'), findsOneWidget);
    }
    expect(find.text('File ${recentPapers + 2}'), findsNothing);
    await tester.tap(find.text('See all'));
    await tester.pumpAndSettle();
    expect(find.byType(AllPapersScreen), findsOneWidget);
    expect(find.text('File 8'), findsOneWidget);
  });

  testWidgets('a paper on guard shows what was done, never its page',
      (tester) async {
    final picker = GonePicker();
    await _pump(
      tester,
      const PapersScreen(),
      FakeLibrary([
        _document(
          1,
          'Lease (on guard).pdf',
          source: LibrarySource.guarded,
          done: (blackedOut: 2, cleaned: true, locked: false),
        ),
      ]),
      picker: picker,
    );
    expect(find.text('On guard'), findsOneWidget);
    expect(find.text('Put on guard'), findsNothing);
    expect(tester.widget<DressedPage>(find.byType(DressedPage)).jacket, isTrue);
    expect(find.byType(PagePicture), findsNothing);

    await tester.tap(find.text('What was done'));
    await tester.pumpAndSettle();
    expect(factOf(tester, 'Blacked out'), '2 places');
    expect(factOf(tester, 'Hidden details'), 'Removed');
    expect(factOf(tester, 'Password'), 'Off');
    expect(factOf(tester, 'Your original'), 'Not changed');
  });

  testWidgets('a new folder is named and filled in one go', (tester) async {
    final library = FakeLibrary(_three);
    await _pump(tester, const AllPapersScreen(), library);
    await tester.tap(find.byTooltip('New folder'));
    await tester.pumpAndSettle();
    expect(canPress(tester, 'Make folder'), isFalse);
    await tester.enterText(find.byType(TextField), 'Taxes');
    await tester.pumpAndSettle();
    expect(canPress(tester, 'Make folder'), isFalse, reason: 'nothing in it');
    await tester.tap(find.text('Signed offer'));
    await tester.pumpAndSettle();
    await press(tester, 'Make folder');
    expect(library.calls, ['move 2 Taxes']);
  });

  testWidgets('turned off, All papers says so and where to turn it on',
      (tester) async {
    await _pump(tester, const AllPapersScreen(), FakeLibrary([], on: false));
    expect(find.textContaining('is not remembering files'), findsOneWidget);
    expect(
      find.textContaining('You can turn that on in Settings'),
      findsOneWidget,
    );
  });

  testWidgets('turned off, Papers offers to turn it on', (tester) async {
    final library = FakeLibrary([], on: false);
    await _pump(tester, const PapersScreen(), library);
    expect(find.text('No papers yet'), findsOneWidget);
    await tester.tap(find.text('List what I open'));
    await tester.pumpAndSettle();
    expect(library.calls, ['enabled=true']);
    expect(find.text('List what I open'), findsNothing);
  });

  testWidgets('where nothing can be listed or scanned, nothing offers to',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      final library = FakeLibrary([], on: false);
      await _pump(tester, const PapersScreen(), library);
      expect(find.text('List what I open'), findsNothing);
      expect(find.textContaining('scan a page'), findsNothing);
      expect(find.textContaining('Scan is not on iPhone yet'), findsOneWidget);
      await _pump(tester, const ToolsScreen(), library);
      expect(find.byTooltip('Search papers'), findsNothing);
      await _pump(tester, const SettingsScreen(), library);
      expect(find.text('Navy'), findsOneWidget);
      expect(find.text('Remember files'), findsNothing);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('a second tap on Make folder closes nothing else',
      (tester) async {
    await _pump(tester, const AllPapersScreen(), FakeLibrary(_three));
    unawaited(
      Navigator.of(tester.element(find.byType(AllPapersScreen))).push(
        MaterialPageRoute<void>(builder: (_) => const NewFolderScreen()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Taxes');
    await tester.tap(find.text('Signed offer'));
    await tester.pumpAndSettle();
    final make = tester.widget<InkWell>(actionButton('Make folder')).onTap!;
    make();
    make();
    await tester.pumpAndSettle();
    expect(find.byType(NewFolderScreen), findsNothing);
    expect(find.byType(AllPapersScreen), findsOneWidget);
  });

  testWidgets('it is turned on in Settings', (tester) async {
    final library = FakeLibrary([], on: false);
    await _pump(tester, const SettingsScreen(), library);
    expect(isTicked(tester, 'Remember files'), isFalse);

    await revealAndTap(tester, find.text('Remember files'));
    expect(library.calls, ['enabled=true']);
    expect(isTicked(tester, 'Remember files'), isTrue);
  });

  testWidgets('turning it off asks first, then forgets', (tester) async {
    final library = FakeLibrary(_three);
    await _pump(tester, const SettingsScreen(), library);

    await revealAndTap(tester, find.text('Remember files'));
    await press(tester, 'Cancel');
    expect(library.calls, isEmpty);

    await revealAndTap(tester, find.text('Remember files'));
    await press(tester, 'Forget');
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
    expect(
      find.text('What you save with a tool is listed here.'),
      findsOneWidget,
    );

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
