import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/widgets/tool_layouts.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/pdf_tools_backend.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/organize_screen.dart';
import 'package:paperwarden/screens/pdf_tool_screen.dart'
    show pdfToolsBackendProvider;
import 'package:paperwarden/screens/viewer_screen.dart'
    show documentPickerProvider, viewerBackendProvider;
import 'package:paperwarden/src/rust/api/document.dart';
import 'package:paperwarden/src/rust/api/probe.dart';
import 'package:paperwarden/src/rust/api/transform.dart';
import 'package:paperwarden/theme/app_theme.dart';

import 'jacket_helpers.dart';

class _FakeCopy implements PrivateCopy {
  _FakeCopy(this.destination);

  @override
  final String destination;

  int closed = 0;

  @override
  int get maxBytes => 1 << 20;

  @override
  Future<int> verify() async => 4096;

  @override
  void close() => closed++;
}

Future<PickedPdf> _picked(_FakeCopy copy, String name) async {
  final picker = DocumentPicker(prepare: (_) async => copy);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(pickerChannel, (call) async {
    return switch (call.method) {
      'pickedDir' => '/private/picked',
      _ => {'result': 'picked', 'name': name},
    };
  });
  final result = await picker.pick();
  messenger.setMockMethodCallHandler(pickerChannel, null);
  return result as PickedPdf;
}

class _QueuePicker extends DocumentPicker {
  _QueuePicker(this.results);

  final List<PickResult> results;

  @override
  Future<PickResult> pick() async =>
      results.isEmpty ? const PickCancelled() : results.removeAt(0);
}

class _FakeBackend implements PdfToolsBackend {
  final transforms = <PdfTransform>[];
  BridgeErrorKind? failWith;
  final saved = <String>[];
  final discarded = <ResultPdf>[];
  var resultBytes = 2048;

  @override
  Future<ResultPdf> transform(
    String path,
    PdfTransform transform,
    ViewerCancel cancel,
  ) async {
    transforms.add(transform);
    final kind = failWith;
    if (kind != null) throw BridgeError(kind: kind, message: 'test');
    return ResultPdf(path: '/private/results/r.pdf', bytes: resultBytes);
  }

  @override
  Future<bool> save(ResultPdf result, String name) async {
    saved.add(name);
    return true;
  }

  @override
  void discard(ResultPdf result) => discarded.add(result);
}

/// Draws every page of a [pages]-page document, or fails if [fail].
class _Viewer implements ViewerBackend {
  _Viewer(this.image, {this.pages = 3, this.fail = false});

  final ui.Image image;
  final int pages;
  final bool fail;
  final drawn = <int>[];

  @override
  Future<DocumentCheck> check(String path, ViewerCancel cancel) =>
      throw UnimplementedError();

  @override
  Future<PageImage> render(
    String path, {
    required int page,
    required int maxWidth,
    required int maxHeight,
    required ViewerCancel cancel,
  }) async {
    drawn.add(page);
    if (fail) {
      throw const BridgeError(kind: BridgeErrorKind.refused, message: 'test');
    }
    return PageImage(image: image.clone(), pageCount: pages, text: '');
  }
}

void main() {
  late ui.Image image;
  late _FakeBackend backend;
  late _FakeCopy copy;

  setUpAll(() async {
    image = await createTestImage(width: 60, height: 80);
  });

  setUp(() {
    backend = _FakeBackend();
    copy = _FakeCopy('/private/picked/report.pdf');
  });

  Future<_Viewer> show(
    WidgetTester tester, {
    int pages = 3,
    bool fail = false,
  }) async {
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final viewer = _Viewer(image, pages: pages, fail: fail);
    final picked = await _picked(copy, 'Report.pdf');
    await tester.pumpWidget(ProviderScope(
      overrides: [
        pdfToolsBackendProvider.overrideWithValue(backend),
        viewerBackendProvider.overrideWithValue(viewer),
        documentPickerProvider.overrideWithValue(_QueuePicker([picked])),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const OrganizeScreen()),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Choose PDF'));
    await tester.pumpAndSettle();
    return viewer;
  }

  List<int> sentOrder() => backend.transforms.single.order.toList();

  test('names and counts read plainly', () {
    expect(organizedFileName('Report.pdf'), 'Report (organized).pdf');
    expect(organizedFileName(null), 'Document (organized).pdf');
    expect(pagesCount(1), '1 page');
    expect(pagesCount(4), '4 pages');
  });

  testWidgets('every page is listed, drawn, and nothing changes yet',
      (tester) async {
    final viewer = await show(tester);
    for (final page in [1, 2, 3]) {
      expect(gridPage(page), findsOneWidget);
    }
    expect(find.text('3 pages'), findsOneWidget);
    expect(viewer.drawn.toSet(), {0, 1, 2});
    expect(canPress(tester, 'Make new PDF'), isFalse);
  });

  testWidgets('removing and repeating pages sends that order', (tester) async {
    await show(tester);
    await actOnPage(tester, 2, 'Remove');
    expect(find.text('2 pages'), findsOneWidget);
    await actOnPage(tester, 3, 'Repeat');
    expect(find.text('Page 3 of 3 chosen'), findsOneWidget);
    expect(gridPage(3), findsNWidgets(2));

    await press(tester, 'Make new PDF');
    final sent = backend.transforms.single;
    expect(sent.kind, PdfTransformKind.arrange);
    expect(sentOrder(), [1, 3, 3]);
    expect(find.text('Your new PDF is ready'), findsOneWidget);

    // Back to the list, which deletes the result.
    await tester.tap(find.text('Back to the pages'));
    await tester.pumpAndSettle();
    expect(backend.discarded, hasLength(1));
    expect(gridPage(1), findsOneWidget);

    await press(tester, 'Make new PDF');
    await press(tester, 'Save to device');
    expect(backend.saved, ['Report (organized).pdf']);
    expect(find.text(savedMessage), findsOneWidget);
  });

  testWidgets('dragging a page moves it', (tester) async {
    await show(tester);
    final gesture = await tester.startGesture(tester.getCenter(gridPage(1)));
    await tester.pump(const Duration(seconds: 1));
    await gesture.moveTo(tester.getCenter(gridPage(2)));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();

    await press(tester, 'Make new PDF');
    expect(sentOrder(), [2, 1, 3]);
  });

  testWidgets('earlier and later move it without dragging', (tester) async {
    await show(tester);
    await actOnPage(tester, 3, 'Earlier');
    expect(find.text('Page 2 of 3 chosen'), findsOneWidget);
    await tester.tap(find.text('Earlier'));
    await tester.pumpAndSettle();
    await press(tester, 'Make new PDF');
    expect(sentOrder(), [3, 1, 2]);
  });

  testWidgets('undo brings a page back; the last page stays', (tester) async {
    await show(tester, pages: 2);
    await actOnPage(tester, 1, 'Remove');
    expect(find.text('1 page'), findsOneWidget);
    // The last one can't be removed.
    await actOnPage(tester, 2, 'Remove');
    expect(gridPage(2), findsOneWidget);
    await tester.tap(find.byTooltip('Undo'));
    await tester.pumpAndSettle();
    expect(find.text('2 pages'), findsOneWidget);
    expect(canPress(tester, 'Make new PDF'), isFalse);

    // The message that says it is gone goes away by itself.
    await actOnPage(tester, 1, 'Remove');
    expect(find.byType(SnackBarAction), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBarAction), findsNothing);
    await tester.tap(find.byTooltip('Undo'));
    await tester.pumpAndSettle();

    // Its button brings the page back too.
    await actOnPage(tester, 1, 'Remove');
    await tester.tap(find.widgetWithText(SnackBarAction, 'Undo'));
    await tester.pumpAndSettle();
    expect(gridPage(1), findsOneWidget);
  });

  testWidgets('a PDF of too many pages is refused', (tester) async {
    await show(tester, pages: maxOrganizedPages + 1);
    expect(
        find.text(tooManyPagesMessage(maxOrganizedPages + 1)), findsOneWidget);
    expect(backend.transforms, isEmpty);
  });

  testWidgets('an unreadable PDF says so', (tester) async {
    await show(tester, fail: true);
    expect(find.text("Couldn't open this PDF"), findsOneWidget);
    expect(find.text(organizeFailureReason(BridgeErrorKind.refused)),
        findsOneWidget);
  });

  testWidgets('a failed run goes back to the list', (tester) async {
    backend.failWith = BridgeErrorKind.timedOut;
    await show(tester);
    await actOnPage(tester, 1, 'Remove');
    await press(tester, 'Make new PDF');
    expect(find.text("Couldn't make the new PDF"), findsOneWidget);
    await press(tester, 'Back');
    expect(find.text('2 pages'), findsOneWidget);
    expect(canPress(tester, 'Make new PDF'), isTrue);
  });

  testWidgets('leaving asks once the pages were changed', (tester) async {
    await show(tester);
    await actOnPage(tester, 3, 'Earlier');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Leave without saving?'), findsOneWidget);
    await press(tester, 'Stay');
    await tester.pumpAndSettle();

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Leave'));
    await tester.pumpAndSettle();
    expect(find.text('Open'), findsOneWidget);
  });
}
