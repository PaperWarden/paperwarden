import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/pdf_tools_backend.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/merge_screen.dart' show savedMessage;
import 'package:paperwarden/screens/organize_screen.dart';
import 'package:paperwarden/screens/pdf_tool_screen.dart'
    show pdfToolsBackendProvider;
import 'package:paperwarden/screens/viewer_screen.dart'
    show documentPickerProvider, viewerBackendProvider;
import 'package:paperwarden/src/rust/api/document.dart';
import 'package:paperwarden/src/rust/api/probe.dart';
import 'package:paperwarden/src/rust/api/transform.dart';
import 'package:paperwarden/theme/app_theme.dart';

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

  Finder make(int pages) =>
      find.widgetWithText(FilledButton, 'Make ${pagesCount(pages)}');

  List<int> sentOrder() => backend.transforms.single.order.toList();

  test('names and counts read plainly', () {
    expect(organizedFileName('Report.pdf'), 'Report (organized).pdf');
    expect(organizedFileName(null), 'Document (organized).pdf');
    expect(pagesCount(1), '1 page');
    expect(pagesCount(4), '4 pages');
    expect(organizedSummary(3, 2), '3 pages → 2 pages');
  });

  testWidgets('every page is listed, drawn, and nothing changes yet',
      (tester) async {
    final viewer = await show(tester);
    for (final page in [1, 2, 3]) {
      expect(find.text('Page $page'), findsOneWidget);
    }
    expect(find.text('3 pages → 3 pages'), findsOneWidget);
    expect(viewer.drawn.toSet(), {0, 1, 2});
    expect(tester.widget<FilledButton>(make(3)).onPressed, isNull);
  });

  testWidgets('removing and repeating pages sends that order', (tester) async {
    await show(tester);
    await tester.tap(find.byTooltip('Remove page 2'));
    await tester.pumpAndSettle();
    expect(find.text('3 pages → 2 pages'), findsOneWidget);
    await tester.tap(find.byTooltip('Repeat page 3'));
    await tester.pumpAndSettle();
    expect(find.text('3 pages → 3 pages'), findsOneWidget);
    expect(find.text('Page 3'), findsNWidgets(2));
    expect(find.textContaining('repeated'), findsNWidgets(2));

    await tester.tap(make(3));
    await tester.pumpAndSettle();
    final sent = backend.transforms.single;
    expect(sent.kind, PdfTransformKind.arrange);
    expect(sentOrder(), [1, 3, 3]);
    expect(find.text('Your new PDF is ready'), findsOneWidget);

    await tester.tap(find.text('Save to device'));
    await tester.pumpAndSettle();
    expect(backend.saved, ['Report (organized).pdf']);
    expect(find.text(savedMessage), findsOneWidget);

    // Back to the list, which deletes the result.
    await tester.tap(find.widgetWithText(TextButton, 'Back'));
    await tester.pumpAndSettle();
    expect(backend.discarded, hasLength(1));
    expect(find.text('Page 1'), findsOneWidget);
  });

  testWidgets('dragging a page moves it', (tester) async {
    await show(tester);
    final handle = find.byIcon(Icons.drag_handle).first;
    final gesture = await tester.startGesture(tester.getCenter(handle));
    await tester.pump(const Duration(milliseconds: 100));
    await gesture.moveBy(const Offset(0, 80));
    await tester.pump();
    await gesture.moveBy(const Offset(0, 80));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(FilledButton, 'Make 3 pages'));
    await tester.pumpAndSettle();
    expect(sentOrder(), [2, 1, 3]);
  });

  testWidgets('reset brings every page back; the last page stays',
      (tester) async {
    await show(tester, pages: 2);
    await tester.tap(find.byTooltip('Remove page 1'));
    await tester.pumpAndSettle();
    expect(find.text('2 pages → 1 page'), findsOneWidget);
    expect(
      tester
          .widget<IconButton>(
              find.widgetWithIcon(IconButton, Icons.delete_outline))
          .onPressed,
      isNull,
    );
    await tester.tap(find.text('Reset'));
    await tester.pumpAndSettle();
    expect(find.text('2 pages → 2 pages'), findsOneWidget);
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
    await tester.tap(find.byTooltip('Remove page 1'));
    await tester.pumpAndSettle();
    await tester.tap(make(2));
    await tester.pumpAndSettle();
    expect(find.text("Couldn't make the new PDF"), findsOneWidget);
    await tester.tap(find.widgetWithText(OutlinedButton, 'Back'));
    await tester.pumpAndSettle();
    expect(find.text('2 pages → 2 pages'), findsNothing);
    expect(find.text('3 pages → 2 pages'), findsOneWidget);
  });
}
