import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/widgets/tool_layouts.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/pdf_tools_backend.dart';
import 'package:paperwarden/documents/privacy_backend.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/pdf_tool_screen.dart'
    show pdfToolsBackendProvider;
import 'package:paperwarden/screens/privacy_screen.dart'
    show privacyBackendProvider;
import 'package:paperwarden/screens/sign_screen.dart';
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

/// Draws any page of a [pages]-page document, or fails if [fail].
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

class _Privacy implements PrivacyBackend {
  _Privacy({this.signed = false});

  final bool signed;

  @override
  Future<PdfInspection> inspect(String path, ViewerCancel cancel) async =>
      PdfInspection(
        active: const [],
        hidden: [if (signed) PdfHiddenData.signature],
        properties: const [],
        earlierVersions: 0,
        damaged: false,
      );

  @override
  Future<ResultPdf> clean(String path, PdfClean clean, ViewerCancel cancel) =>
      throw UnimplementedError();

  @override
  Future<bool> save(ResultPdf result, String name) =>
      throw UnimplementedError();

  @override
  void discard(ResultPdf result) {}
}

void main() {
  late ui.Image image;
  late _FakeBackend backend;
  late _FakeCopy copy;

  setUpAll(() async {
    image = await createTestImage(width: 600, height: 800);
  });

  setUp(() {
    backend = _FakeBackend();
    copy = _FakeCopy('/private/picked/lease.pdf');
  });

  Future<_Viewer> show(
    WidgetTester tester, {
    int pages = 3,
    bool fail = false,
    bool signed = false,
  }) async {
    tester.view.physicalSize = const Size(800, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final viewer = _Viewer(image, pages: pages, fail: fail);
    final picked = await _picked(copy, 'Lease.pdf');
    await tester.pumpWidget(ProviderScope(
      overrides: [
        pdfToolsBackendProvider.overrideWithValue(backend),
        viewerBackendProvider.overrideWithValue(viewer),
        privacyBackendProvider.overrideWithValue(_Privacy(signed: signed)),
        documentPickerProvider.overrideWithValue(_QueuePicker([picked])),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const SignScreen()),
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

  /// Draws one quick, mostly vertical stroke on the pad, as a finger does:
  /// a list around the pad must not take it for a scroll.
  Future<void> draw(WidgetTester tester) async {
    final pad = find.byType(SignaturePad);
    await tester.dragFrom(
      tester.getCenter(pad) - const Offset(60, 60),
      const Offset(50, 140),
    );
    await tester.pump();
  }

  /// Where the page shown as [page] is on the screen.
  Finder pagePicture(int page) => find.bySemanticsLabel(
        RegExp('^Page $page[.,]'),
      );

  test('the signed copy is named after the original', () {
    expect(signedFileName('Lease.pdf'), 'Lease (signed).pdf');
    expect(signedFileName(null), 'Document (signed).pdf');
  });

  testWidgets('draw, place and sign; the strokes go to the service',
      (tester) async {
    final viewer = await show(tester);
    expect(viewer.drawn, [0]);
    expect(find.text('Draw your signature'), findsOneWidget);
    expect(find.text(visibleOnlyMessage), findsOneWidget);
    expect(canPress(tester, 'Place it'), isFalse);

    await draw(tester);
    expect(canPress(tester, 'Place it'), isTrue);
    await tester.tap(find.text('Black'));
    await tester.pump();
    await press(tester, 'Place it');
    expect(find.bySemanticsLabel(RegExp('^Page 1, with your signature')),
        findsOneWidget);
    expect(find.text(alreadySignedMessage), findsNothing);

    // To page 2, which is drawn, and sign there.
    await tester.tap(pagePicture(2));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(RegExp('^Page 2, with your signature')),
        findsOneWidget);
    expect(viewer.drawn, containsAll([0, 1]));
    await press(tester, 'Sign');

    final sent = backend.transforms.single;
    expect(sent.kind, PdfTransformKind.sign);
    final signature = sent.signature!;
    expect(signature.page, 2);
    expect(signature.ink, PdfInk.black);
    expect(signature.strokeLengths, hasLength(1));
    expect(signature.points.length, signature.strokeLengths.single * 2);
    expect(signature.x + signature.width, lessThanOrEqualTo(65535));
    expect(signature.y + signature.height, lessThanOrEqualTo(65535));
    expect(find.text('Your PDF is signed'), findsOneWidget);

    // Back to placing deletes the result.
    await revealAndTap(tester, find.text('Move the signature'));
    expect(backend.discarded, hasLength(1));
    await press(tester, 'Sign');

    await press(tester, 'Save to device');
    expect(backend.saved, ['Lease (signed).pdf']);
    expect(find.text(savedMessage), findsOneWidget);

    // Leaving deletes it too, and releases the copy.
    await goBack(tester);
    expect(backend.discarded, hasLength(2));
    expect(copy.closed, 1);
  });

  testWidgets('dragging moves the signature on the page', (tester) async {
    await show(tester);
    await draw(tester);
    await press(tester, 'Place it');
    final box = find.byKey(signatureBoxKey);
    await tester.drag(box, const Offset(-2000, -2000));
    await tester.pumpAndSettle();
    await press(tester, 'Sign');
    final signature = backend.transforms.single.signature!;
    // As far up and left as it goes.
    expect((signature.x, signature.y), (0, 0));
  });

  testWidgets('a corner resizes it, and the opposite corner stays',
      (tester) async {
    await show(tester);
    await draw(tester);
    await press(tester, 'Place it');
    final box = find.byKey(signatureBoxKey);
    final before = tester.getRect(box);
    const reach = Offset(20, 20);
    await tester.dragFrom(before.topLeft + reach, const Offset(40, 0));
    await tester.pumpAndSettle();
    final after = tester.getRect(box);
    expect(after.width, lessThan(before.width));
    expect(after.right, moreOrLessEquals(before.right, epsilon: 0.5));
    expect(after.bottom, moreOrLessEquals(before.bottom, epsilon: 0.5));
  });

  testWidgets('the size can be set without dragging', (tester) async {
    await show(tester);
    await draw(tester);
    await press(tester, 'Place it');
    final before = tester.getSize(find.byKey(signatureBoxKey)).width;
    await tester.drag(find.byType(Slider), const Offset(-300, 0));
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byKey(signatureBoxKey)).width,
      lessThan(before),
    );
  });

  testWidgets('a touch is a dot; undo and clear', (tester) async {
    await show(tester);
    await tester.tap(find.byType(SignaturePad));
    await tester.pump();
    expect(canPress(tester, 'Place it'), isTrue);
    await draw(tester);
    await tester.tap(find.byTooltip('Undo'));
    await tester.pump();
    expect(canPress(tester, 'Place it'), isTrue);
    await tester.tap(find.text('Clear'));
    await tester.pump();
    expect(canPress(tester, 'Place it'), isFalse);
  });

  testWidgets('a digitally signed PDF says the copy will not be',
      (tester) async {
    await show(tester, signed: true);
    await draw(tester);
    await press(tester, 'Place it');
    expect(find.text(alreadySignedMessage), findsOneWidget);
  });

  testWidgets('an unreadable PDF says so', (tester) async {
    await show(tester, fail: true);
    expect(find.text("Couldn't open this PDF"), findsOneWidget);
    expect(
        find.text(signFailureReason(BridgeErrorKind.refused)), findsOneWidget);
  });

  testWidgets('a failed signing goes back to placing', (tester) async {
    backend.failWith = BridgeErrorKind.timedOut;
    await show(tester);
    await draw(tester);
    await press(tester, 'Place it');
    await press(tester, 'Sign');
    expect(find.text("Couldn't sign this PDF"), findsOneWidget);
    expect(
        find.text(signFailureReason(BridgeErrorKind.timedOut)), findsOneWidget);
    await press(tester, 'Back');
    expect(find.text('Place your signature'), findsOneWidget);
  });

  testWidgets('leaving asks once something is drawn', (tester) async {
    await show(tester);
    await draw(tester);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Leave without saving?'), findsOneWidget);
    await press(tester, 'Stay');
    await tester.pumpAndSettle();
    expect(canPress(tester, 'Place it'), isTrue);
  });
}
