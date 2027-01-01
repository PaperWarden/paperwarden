import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/widgets/paper.dart';
import 'package:paperwarden/widgets/tool_layouts.dart';
import 'package:paperwarden/documents/document_copy.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/scan_backend.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/images_to_pdf_screen.dart';
import 'package:paperwarden/screens/ocr_screen.dart' show imagePickerProvider;
import 'package:paperwarden/screens/scan_screen.dart' show scanBackendProvider;
import 'package:paperwarden/screens/viewer_screen.dart'
    show viewerBackendProvider;
import 'package:paperwarden/src/rust/api/document.dart';
import 'package:paperwarden/src/rust/api/probe.dart';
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

  /// How many are chosen each time.
  int most = 1;

  @override
  Future<PickResult> pick() async =>
      results.isEmpty ? const PickCancelled() : results.removeAt(0);

  /// As many as are left in the queue, up to [most].
  @override
  Future<PickedSeveral> pickSeveral(int limit) async {
    final taken = <PickResult>[];
    while (taken.length < math.min(limit, most) && results.isNotEmpty) {
      taken.add(results.removeAt(0));
    }
    return PickedSeveral(
      files: taken.whereType<PickedPdf>().toList(),
      failures: [for (final one in taken.whereType<PickFailed>()) one.reason],
    );
  }
}

class _FakeBackend implements ScanBackend {
  /// Fails the call with this index (0-based), if set.
  int? failAt;
  final calls = <(String, ScanMode)>[];
  final combined = <List<String>>[];
  final saved = <String>[];
  final discarded = <String>[];

  @override
  Future<ResultPdf> scan(
    String path,
    ViewerCancel cancel, {
    ScanMode mode = ScanMode.correct,
  }) async {
    final index = calls.length;
    calls.add((path, mode));
    if (failAt == index) {
      throw const BridgeError(kind: BridgeErrorKind.refused, message: 'test');
    }
    return ResultPdf(path: '/results/${mode.name}-$index.pdf', bytes: 1000);
  }

  @override
  Future<ResultPdf> combine(List<ResultPdf> pages, ViewerCancel cancel) async {
    combined.add([for (final page in pages) page.path]);
    if (pages.length == 1) return pages.single;
    return const ResultPdf(path: '/results/merged.pdf', bytes: 9000);
  }

  @override
  Future<bool> save(ResultPdf document, String name) async {
    saved.add(name);
    return true;
  }

  @override
  void discard(ResultPdf pdf) => discarded.add(pdf.path);
}

class _Viewer implements ViewerBackend {
  _Viewer(this.image);

  final ui.Image image;
  final rendered = <String>[];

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
    rendered.add(path);
    return PageImage(image: image.clone(), pageCount: 1, text: '');
  }
}

void main() {
  late ui.Image image;
  late _FakeBackend backend;
  late List<_FakeCopy> copies;
  late _Viewer viewer;

  setUpAll(() async {
    image = await createTestImage(width: 60, height: 80);
  });

  setUp(() {
    backend = _FakeBackend();
    copies = [];
  });

  Future<void> show(
    WidgetTester tester, {
    int images = 2,
    int most = 1,
  }) async {
    final results = <PickResult>[];
    for (var i = 0; i < images; i++) {
      final copy = _FakeCopy('/private/picked/image-$i');
      copies.add(copy);
      results.add(await _picked(copy, 'photo-$i.jpg'));
    }
    viewer = _Viewer(image);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        scanBackendProvider.overrideWithValue(backend),
        imagePickerProvider
            .overrideWithValue(_QueuePicker(results)..most = most),
        viewerBackendProvider.overrideWithValue(viewer),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const ImagesToPdfScreen(),
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  Future<void> addImages(WidgetTester tester, int count) async {
    await press(tester, 'Choose images');
    for (var i = 1; i < count; i++) {
      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();
    }
  }

  test('saved names carry the date and time', () {
    expect(imagesFileName(DateTime(2026, 12, 4, 9, 5)),
        'Images 2026-12-04 09.05.pdf');
  });

  testWidgets('images are kept as they are, at the chosen page size',
      (tester) async {
    await show(tester);
    await addImages(tester, 1);
    await tester.tap(find.text('A4'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();

    expect(backend.calls, [
      ('/private/picked/image-0', ScanMode.fitImage),
      ('/private/picked/image-0', ScanMode.a4),
      ('/private/picked/image-1', ScanMode.a4),
    ]);
    expect(find.bySemanticsLabel('Page 1, photo-0.jpg'), findsOneWidget);
    expect(find.bySemanticsLabel('Page 2, photo-1.jpg'), findsOneWidget);
    expect(
      viewer.rendered,
      containsAllInOrder(['/results/a4-1.pdf', '/results/a4-2.pdf']),
    );
    // The copies stay, so the page size can still change.
    expect(copies.map((copy) => copy.closed), [0, 0]);

    await actOnPage(tester, 2, 'Move earlier');
    await press(tester, 'Make PDF, 2 pages');
    expect(backend.combined.single, ['/results/a4-2.pdf', '/results/a4-1.pdf']);
    expect(find.text('Your pictures are one PDF'), findsOneWidget);

    await press(tester, 'Save to device');
    expect(backend.saved.single, startsWith('Images '));
    expect(find.text(savedMessage), findsOneWidget);

    await goBack(tester);
    expect(copies.map((copy) => copy.closed), [1, 1]);
    expect(
      backend.discarded,
      containsAll(
          ['/results/merged.pdf', '/results/a4-1.pdf', '/results/a4-2.pdf']),
    );
  });

  testWidgets('changing the page size remakes every page', (tester) async {
    await show(tester);
    await addImages(tester, 2);
    expect(
        backend.calls.map((call) => call.$2), everyElement(ScanMode.fitImage));

    await tester.tap(find.text('Letter'));
    await tester.pumpAndSettle();
    expect(backend.calls.skip(2), [
      ('/private/picked/image-0', ScanMode.letter),
      ('/private/picked/image-1', ScanMode.letter),
    ]);
    expect(backend.discarded,
        ['/results/fitImage-0.pdf', '/results/fitImage-1.pdf']);
    expect(viewer.rendered.skip(2),
        ['/results/letter-2.pdf', '/results/letter-3.pdf']);

    await press(tester, 'Make PDF, 2 pages');
    expect(backend.combined.single,
        ['/results/letter-2.pdf', '/results/letter-3.pdf']);
  });

  testWidgets('a failed change keeps the pages as they were', (tester) async {
    await show(tester);
    await addImages(tester, 2);
    backend.failAt = 3;

    await tester.tap(find.text('A4'));
    await tester.pumpAndSettle();
    expect(
        find.text(imageFailureReason(BridgeErrorKind.refused)), findsOneWidget);
    // The one page made before the failure is thrown away.
    expect(backend.discarded, ['/results/a4-2.pdf']);
    expect(
        tester
            .widget<CellBar<ImagePageSize>>(find.byType(CellBar<ImagePageSize>))
            .chosen,
        ImagePageSize.fit);
    // Let the message go: it covers the buttons.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    await press(tester, 'Make PDF, 2 pages');
    expect(backend.combined.single,
        ['/results/fitImage-0.pdf', '/results/fitImage-1.pdf']);
  });

  testWidgets('an image that cannot be read is not added, and its copy goes',
      (tester) async {
    await show(tester, images: 1);
    backend.failAt = 0;
    await addImages(tester, 1);
    expect(
        find.text(imageFailureReason(BridgeErrorKind.refused)), findsOneWidget);
    expect(jacketButton('Make PDF, 1 page'), findsNothing);
    expect(copies.single.closed, 1);
  });

  testWidgets('of several images at once, only the unreadable is left out',
      (tester) async {
    await show(tester, images: 3, most: 3);
    backend.failAt = 1;
    await addImages(tester, 1);
    expect(gridPage(2), findsOneWidget);
    expect(gridPage(3), findsNothing);
    expect(
        find.text(imageFailureReason(BridgeErrorKind.refused)), findsOneWidget);
    expect([for (final copy in copies) copy.closed], [0, 1, 0]);
  });

  testWidgets('a picker failure says why', (tester) async {
    viewer = _Viewer(image);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        scanBackendProvider.overrideWithValue(backend),
        imagePickerProvider.overrideWithValue(
            _QueuePicker([const PickFailed(PickFailure.tooLarge)])),
        viewerBackendProvider.overrideWithValue(viewer),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: const ImagesToPdfScreen(),
      ),
    ));
    await tester.tap(find.text('Choose images'));
    await tester.pumpAndSettle();
    expect(find.text(pickFailureMessage(PickFailure.tooLarge)), findsOneWidget);
    expect(backend.calls, isEmpty);
  });

  testWidgets('one image is its own document and stays a page', (tester) async {
    await show(tester, images: 1);
    await addImages(tester, 1);
    await press(tester, 'Make PDF, 1 page');
    expect(find.text('Your picture is a PDF'), findsOneWidget);
    expect(backend.combined.single, ['/results/fitImage-0.pdf']);
    // Going back to the images keeps the page the document was.
    await tester.tap(find.text('Back to the pictures'));
    await tester.pumpAndSettle();
    expect(backend.discarded, isEmpty);
    expect(jacketButton('Make PDF, 1 page'), findsOneWidget);
  });
}
