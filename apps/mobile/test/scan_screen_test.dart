import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/widgets/file_picking.dart';
import 'package:paperwarden/widgets/tool_layouts.dart';
import 'package:paperwarden/documents/document_copy.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/scan_backend.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/ocr_screen.dart' show imagePickerProvider;
import 'package:paperwarden/screens/scan_screen.dart';
import 'package:paperwarden/screens/viewer_screen.dart'
    show viewerBackendProvider;
import 'package:paperwarden/src/rust/api/document.dart';
import 'package:paperwarden/src/rust/api/probe.dart';
import 'package:paperwarden/settings/settings_backend.dart';
import 'package:paperwarden/settings/tool_pages.dart';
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

Future<PickedPdf> _picked(_FakeCopy copy) async {
  final picker = DocumentPicker(prepare: (_) async => copy);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(pickerChannel, (call) async {
    return switch (call.method) {
      'pickedDir' => '/private/picked',
      _ => {'result': 'picked'},
    };
  });
  final result = await picker.pick();
  messenger.setMockMethodCallHandler(pickerChannel, null);
  return result as PickedPdf;
}

/// Answers both the camera and the picker from one queue, and records which
/// was asked.
class _QueuePicker extends DocumentPicker {
  _QueuePicker(this.results);

  final List<PickResult> results;
  final asked = <String>[];

  PickResult _next() =>
      results.isEmpty ? const PickCancelled() : results.removeAt(0);

  @override
  Future<PickResult> pick() async {
    asked.add('pick');
    return _next();
  }

  @override
  Future<PickResult> takePhoto() async {
    asked.add('camera');
    return _next();
  }
}

class _FakeBackend implements ScanBackend {
  BridgeErrorKind? scanFails;
  BridgeErrorKind? combineFails;
  Completer<void>? hold;
  final scanned = <String>[];
  final combined = <List<String>>[];
  final saved = <(String, String)>[];
  final discarded = <String>[];
  var _pages = 0;

  Future<void> _wait(ViewerCancel cancel) async {
    final wait = hold;
    if (wait == null) return;
    cancel.onCancel(() {
      if (!wait.isCompleted) wait.complete();
    });
    await wait.future;
    if (cancel.isCancelled) {
      throw const BridgeError(
          kind: BridgeErrorKind.cancelled, message: 'cancelled');
    }
  }

  @override
  Future<ResultPdf> scan(
    String path,
    ViewerCancel cancel, {
    ScanMode mode = ScanMode.correct,
  }) async {
    expect(mode, ScanMode.correct, reason: 'Scan always corrects');
    scanned.add(path);
    await _wait(cancel);
    final kind = scanFails;
    if (kind != null) throw BridgeError(kind: kind, message: 'test');
    _pages++;
    return ResultPdf(path: '/results/page-$_pages.pdf', bytes: 1000 * _pages);
  }

  @override
  Future<ResultPdf> combine(List<ResultPdf> pages, ViewerCancel cancel) async {
    combined.add([for (final page in pages) page.path]);
    await _wait(cancel);
    final kind = combineFails;
    if (kind != null) throw BridgeError(kind: kind, message: 'test');
    if (pages.length == 1) return pages.single;
    return const ResultPdf(path: '/results/merged.pdf', bytes: 9000);
  }

  @override
  Future<bool> save(ResultPdf document, String name) async {
    saved.add((document.path, name));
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
  late _QueuePicker picker;
  late _Viewer viewer;

  setUpAll(() async {
    image = await createTestImage(width: 60, height: 80);
  });

  setUp(() {
    backend = _FakeBackend();
    copies = [];
  });

  /// Opens the scan screen with [photos] picked photos queued, followed by
  /// [then].
  Future<void> show(
    WidgetTester tester, {
    int photos = 1,
    List<PickResult> then = const [],
    bool pages = true,
  }) async {
    final results = <PickResult>[];
    for (var i = 0; i < photos; i++) {
      final copy = _FakeCopy('/private/picked/photo-$i');
      copies.add(copy);
      results.add(await _picked(copy));
    }
    picker = _QueuePicker([...results, ...then]);
    viewer = _Viewer(image);
    await tester.pumpWidget(ProviderScope(
      key: UniqueKey(),
      overrides: [
        settingsProvider.overrideWithValue(
          MemorySettings({if (!pages) toolPagesKey: 'off'}),
        ),
        scanBackendProvider.overrideWithValue(backend),
        imagePickerProvider.overrideWithValue(picker),
        viewerBackendProvider.overrideWithValue(viewer),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const ScanScreen(),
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

  /// Photographs a page, from the start screen or after other pages.
  Future<void> takePhoto(WidgetTester tester) async {
    final add = actionButton('Add a page');
    if (add.evaluate().isNotEmpty) {
      await tester.tap(add);
      await tester.pumpAndSettle();
      return;
    }
    await tester.tap(find.text('Take photo'));
    await tester.pumpAndSettle();
  }

  test('scans are named after the time', () {
    expect(
        scanFileName(DateTime(2026, 12, 3, 9, 5)), 'Scan 2026-12-03 09.05.pdf');
  });

  testWidgets('starts with the camera and the picker, and no PDF to make',
      (tester) async {
    await show(tester, photos: 0);

    expect(canPress(tester, 'Take photo'), isTrue);
    expect(canPress(tester, 'Use an image instead'), isTrue);
    expect(find.textContaining('Make PDF'), findsNothing);
  });

  testWidgets('a photo becomes a page, and the photo is released at once',
      (tester) async {
    await show(tester);
    await takePhoto(tester);

    expect(picker.asked, ['camera']);
    expect(backend.scanned, ['/private/picked/photo-0']);
    expect(copies.single.closed, 1);
    expect(gridPage(1), findsOneWidget);
    expect(viewer.rendered, ['/results/page-1.pdf']);
    expect(find.byType(RawImage), findsOneWidget);
    expect(find.text('1 page scanned'), findsOneWidget);
    expect(canPress(tester, 'Make PDF'), isTrue);
  });

  testWidgets('each further page is one tap from the camera', (tester) async {
    await show(tester, photos: 2);
    await takePhoto(tester);

    expect(picker.asked, ['camera']);
    expect(find.text('1 page scanned'), findsOneWidget);
    expect(copies.first.closed, 1);

    // The next page needs one tap too.
    await press(tester, 'Add a page');
    expect(picker.asked, ['camera', 'camera']);
    expect(find.text('2 pages scanned'), findsOneWidget);
  });

  testWidgets('an image can be added to photographed pages', (tester) async {
    await show(tester, photos: 2);
    await takePhoto(tester);
    await revealAndTap(tester, find.text('Add an image instead'));
    expect(picker.asked, ['camera', 'pick']);
    expect(find.text('2 pages scanned'), findsOneWidget);
  });

  testWidgets("without the tools' pages the camera opens once, by itself",
      (tester) async {
    await show(tester, photos: 0, pages: false);
    expect(picker.asked, ['camera']);
    // Nothing was taken, so the page is there, and asks no more by itself.
    expect(canPress(tester, 'Take photo'), isTrue);
    expect(canPress(tester, 'Use an image instead'), isTrue);

    await show(tester, pages: false);
    expect(picker.asked, ['camera']);
    expect(find.text('1 page scanned'), findsOneWidget);
    await actOnPage(tester, 1, 'Remove');
    expect(picker.asked, ['camera']);
  });

  testWidgets('a picked image becomes a page too', (tester) async {
    await show(tester);
    await press(tester, 'Use an image instead');

    expect(picker.asked, ['pick']);
    expect(gridPage(1), findsOneWidget);
  });

  testWidgets('no camera app says so; other failures say why', (tester) async {
    await show(
      tester,
      photos: 0,
      then: const [
        PickFailed(PickFailure.unavailable),
        PickFailed(PickFailure.tooLarge),
      ],
    );
    await takePhoto(tester);
    expect(find.text(noCameraMessage), findsOneWidget);
    // Let the message go: it covers the buttons.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    await press(tester, 'Use an image instead');
    expect(find.text(pickFailureMessage(PickFailure.tooLarge)), findsOneWidget);
    expect(backend.scanned, isEmpty);
  });

  testWidgets('a photo that cannot be scanned adds no page', (tester) async {
    backend.scanFails = BridgeErrorKind.refused;
    await show(tester);
    await takePhoto(tester);

    expect(
        find.text(scanFailureReason(BridgeErrorKind.refused)), findsOneWidget);
    expect(gridPage(1), findsNothing);
    expect(copies.single.closed, 1);
  });

  testWidgets('straightening can be cancelled', (tester) async {
    backend.hold = Completer<void>();
    await show(tester);
    await tester.tap(find.text('Take photo'));
    await tester.pump();
    await tester.pump();

    expect(find.text(straighteningTitle), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(gridPage(1), findsNothing);
    expect(find.text('Take photo'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    expect(copies.single.closed, 1);
  });

  testWidgets('pages can be reordered and removed before the PDF is made',
      (tester) async {
    await show(tester, photos: 3);
    for (var i = 0; i < 3; i++) {
      await takePhoto(tester);
    }
    expect(find.text('3 pages scanned'), findsOneWidget);

    await actOnPage(tester, 3, 'Move earlier');
    await actOnPage(tester, 1, 'Remove');
    expect(backend.discarded, ['/results/page-1.pdf']);
    expect(find.text('2 pages scanned'), findsOneWidget);

    await press(tester, 'Make PDF');
    expect(backend.combined.single,
        ['/results/page-3.pdf', '/results/page-2.pdf']);
    expect(find.text('Your pages are one PDF'), findsOneWidget);

    await press(tester, 'Save to device');
    expect(backend.saved.single.$1, '/results/merged.pdf');
    expect(backend.saved.single.$2, startsWith('Scan '));
    expect(backend.saved.single.$2, endsWith('.pdf'));
    expect(find.text(savedMessage), findsOneWidget);
  });

  testWidgets('going back to the pages discards the merged PDF only',
      (tester) async {
    await show(tester, photos: 2);
    await takePhoto(tester);
    await takePhoto(tester);
    await press(tester, 'Make PDF');

    await tester.tap(find.text('Back to the pages'));
    await tester.pumpAndSettle();
    expect(backend.discarded, ['/results/merged.pdf']);
    expect(gridPage(2), findsOneWidget);
  });

  testWidgets('a one-page scan is that page, kept until the screen closes',
      (tester) async {
    await show(tester);
    await takePhoto(tester);
    await press(tester, 'Make PDF');
    expect(find.text('Your page is a PDF'), findsOneWidget);

    await tester.tap(find.text('Back to the pages'));
    await tester.pumpAndSettle();
    expect(backend.discarded, isEmpty);

    await goBack(tester, answer: 'Leave');
    expect(backend.discarded, ['/results/page-1.pdf']);
  });

  testWidgets('leaving deletes every page and the merged PDF', (tester) async {
    await show(tester, photos: 2);
    await takePhoto(tester);
    await takePhoto(tester);
    await press(tester, 'Make PDF');

    await goBack(tester, answer: 'Leave');
    expect(backend.discarded.toSet(), {
      '/results/merged.pdf',
      '/results/page-1.pdf',
      '/results/page-2.pdf',
    });
  });

  testWidgets('leaving with pages asks first', (tester) async {
    await show(tester);
    await takePhoto(tester);
    await goBack(tester, answer: 'Stay');
    expect(gridPage(1), findsOneWidget);
    expect(backend.discarded, isEmpty);
    await goBack(tester, answer: 'Leave');
    expect(find.byType(ScanScreen), findsNothing);
    expect(backend.discarded, ['/results/page-1.pdf']);
  });

  testWidgets('removing the last page starts over', (tester) async {
    await show(tester);
    await takePhoto(tester);
    await actOnPage(tester, 1, 'Remove');
    expect(canPress(tester, 'Take photo'), isTrue);
    expect(backend.discarded, ['/results/page-1.pdf']);
  });

  testWidgets('a failed combine says why and keeps the pages', (tester) async {
    backend.combineFails = BridgeErrorKind.engineFailed;
    await show(tester, photos: 2);
    await takePhoto(tester);
    await takePhoto(tester);
    await press(tester, 'Make PDF');

    expect(find.text(combineFailureReason(BridgeErrorKind.engineFailed)),
        findsOneWidget);
    expect(gridPage(2), findsOneWidget);
  });

  testWidgets('the camera passes no MIME types, the picker images only',
      (tester) async {
    final calls = <MethodCall>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(pickerChannel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'pickedDir' => '/private/picked',
        _ => {'result': 'cancelled'},
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(pickerChannel, null));
    final picker = DocumentPicker(
      prepare: (_) async => _FakeCopy('/private/picked/x'),
      types: imageTypes,
    );

    expect(await picker.takePhoto(), isA<PickCancelled>());
    expect(await picker.pick(), isA<PickCancelled>());
    final [_, camera, _, pick] = calls;
    expect(camera.method, 'capturePhoto');
    expect(camera.arguments, {
      'destination': '/private/picked/x',
      'maxBytes': 1 << 20,
    });
    expect(pick.method, 'pickPdf');
    expect((pick.arguments as Map)['mimeTypes'], imageTypes);
  });
}
