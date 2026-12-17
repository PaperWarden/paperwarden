import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/pdf_tools_backend.dart';
import 'package:paperwarden/documents/privacy_backend.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/merge_screen.dart' show savedMessage;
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

  FilledButton button(WidgetTester tester, String label) =>
      tester.widget<FilledButton>(find.widgetWithText(FilledButton, label));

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
    expect(button(tester, 'Place on page').onPressed, isNull);

    await draw(tester);
    expect(button(tester, 'Place on page').onPressed, isNotNull);
    await tester.tap(find.text('Black'));
    await tester.pump();
    await tester.tap(find.text('Place on page'));
    await tester.pumpAndSettle();
    expect(find.text('Page 1 of 3'), findsOneWidget);
    expect(find.text(alreadySignedMessage), findsNothing);

    // To page 2, which is drawn, and sign there.
    await tester.tap(find.byTooltip('Next page'));
    await tester.pumpAndSettle();
    expect(find.text('Page 2 of 3'), findsOneWidget);
    expect(viewer.drawn, [0, 1]);
    await tester.tap(find.widgetWithText(FilledButton, 'Sign'));
    await tester.pumpAndSettle();

    final sent = backend.transforms.single;
    expect(sent.kind, PdfTransformKind.sign);
    final signature = sent.signature!;
    expect(signature.page, 2);
    expect(signature.ink, PdfInk.black);
    expect(signature.strokeLengths, hasLength(1));
    expect(signature.points.length, signature.strokeLengths.single * 2);
    expect(signature.x + signature.width, lessThanOrEqualTo(65535));
    expect(signature.y + signature.height, lessThanOrEqualTo(65535));
    expect(find.text('Your signed PDF is ready'), findsOneWidget);

    await tester.tap(find.text('Save to device'));
    await tester.pumpAndSettle();
    expect(backend.saved, ['Lease (signed).pdf']);
    expect(find.text(savedMessage), findsOneWidget);

    // Back to placing deletes the result; leaving releases the copy.
    await tester.tap(find.widgetWithText(TextButton, 'Back'));
    await tester.pumpAndSettle();
    expect(backend.discarded, hasLength(1));
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(copy.closed, 1);
  });

  testWidgets('dragging moves the signature on the page', (tester) async {
    await show(tester);
    await draw(tester);
    await tester.tap(find.text('Place on page'));
    await tester.pumpAndSettle();
    final box = find.byKey(signatureBoxKey);
    await tester.drag(box, const Offset(-2000, -2000));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Sign'));
    await tester.pumpAndSettle();
    final signature = backend.transforms.single.signature!;
    // As far up and left as it goes.
    expect((signature.x, signature.y), (0, 0));
  });

  testWidgets('a touch is a dot; undo and clear', (tester) async {
    await show(tester);
    await tester.tap(find.byType(SignaturePad));
    await tester.pump();
    expect(button(tester, 'Place on page').onPressed, isNotNull);
    await draw(tester);
    await tester.tap(find.byTooltip('Undo'));
    await tester.pump();
    expect(button(tester, 'Place on page').onPressed, isNotNull);
    await tester.tap(find.text('Clear'));
    await tester.pump();
    expect(button(tester, 'Place on page').onPressed, isNull);
  });

  testWidgets('a digitally signed PDF says the copy will not be',
      (tester) async {
    await show(tester, signed: true);
    await draw(tester);
    await tester.tap(find.text('Place on page'));
    await tester.pumpAndSettle();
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
    await tester.tap(find.text('Place on page'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Sign'));
    await tester.pumpAndSettle();
    expect(find.text("Couldn't sign this PDF"), findsOneWidget);
    expect(
        find.text(signFailureReason(BridgeErrorKind.timedOut)), findsOneWidget);
    await tester.tap(find.widgetWithText(OutlinedButton, 'Back'));
    await tester.pumpAndSettle();
    expect(find.text('Page 1 of 3'), findsOneWidget);
  });
}
