import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/pdf_tools_backend.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/merge_screen.dart' show savedMessage;
import 'package:paperwarden/screens/pdf_tool_screen.dart';
import 'package:paperwarden/screens/viewer_screen.dart';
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

/// Draws page 1 of a [pages]-page document, or fails if [fail].
class _Viewer implements ViewerBackend {
  _Viewer(this.image, {this.fail = false});

  final ui.Image image;
  final bool fail;
  var renders = 0;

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
    renders++;
    if (fail) {
      throw const BridgeError(kind: BridgeErrorKind.refused, message: 'test');
    }
    return PageImage(image: image.clone(), pageCount: 7, text: '');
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
    WidgetTester tester,
    PdfTool tool, {
    bool previewFails = false,
  }) async {
    final viewer = _Viewer(image, fail: previewFails);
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
                MaterialPageRoute<void>(
                  builder: (_) => PdfToolScreen(tool: tool),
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
    await tester.tap(find.text('Choose PDF'));
    await tester.pumpAndSettle();
    return viewer;
  }

  Finder action(PdfTool tool) => find.widgetWithText(FilledButton, tool.action);
  bool enabled(WidgetTester tester, PdfTool tool) =>
      tester.widget<FilledButton>(action(tool)).onPressed != null;

  test('result names keep the original name', () {
    expect(
        resultFileName('Report.pdf', PdfTool.rotate), 'Report (rotated).pdf');
    expect(resultFileName('scan.PDF', PdfTool.unlock), 'scan (unlocked).pdf');
    expect(resultFileName(null, PdfTool.repair), 'Document (repaired).pdf');
    expect(resultFileName('.pdf', PdfTool.extract), 'Document (pages).pdf');
  });

  testWidgets('rotate: all pages by default, then some pages', (tester) async {
    final viewer = await show(tester, PdfTool.rotate);
    expect(viewer.renders, 1);
    expect(find.textContaining('7 pages'), findsOneWidget);
    expect(enabled(tester, PdfTool.rotate), isTrue);

    await tester.tap(find.text('180°'));
    await tester.tap(action(PdfTool.rotate));
    await tester.pumpAndSettle();
    var sent = backend.transforms.single;
    expect(sent.kind, PdfTransformKind.rotate);
    expect(sent.quarterTurns, 2);
    expect((sent.firstPage, sent.lastPage), (1, null));
    expect(find.text(PdfTool.rotate.done), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, 'Back'));
    await tester.pumpAndSettle();
    expect(backend.discarded, hasLength(1));
    await tester.tap(find.text('Some pages'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'From page'), '2');
    await tester.enterText(find.widgetWithText(TextField, 'To page'), '9');
    await tester.pump();
    expect(find.textContaining('Enter pages from 1 to 7'), findsOneWidget);
    expect(enabled(tester, PdfTool.rotate), isFalse);
    await tester.enterText(find.widgetWithText(TextField, 'To page'), '4');
    await tester.pump();
    await tester.tap(action(PdfTool.rotate));
    await tester.pumpAndSettle();
    sent = backend.transforms.last;
    expect((sent.firstPage, sent.lastPage), (2, 4));
  });

  testWidgets('extract: the range starts as the whole document',
      (tester) async {
    await show(tester, PdfTool.extract);
    expect(
        tester
            .widget<TextField>(find.widgetWithText(TextField, 'From page'))
            .controller!
            .text,
        '1');
    await tester.enterText(find.widgetWithText(TextField, 'From page'), '3');
    await tester.pump();
    await tester.tap(action(PdfTool.extract));
    await tester.pumpAndSettle();
    final sent = backend.transforms.single;
    expect(sent.kind, PdfTransformKind.extract);
    expect((sent.firstPage, sent.lastPage), (3, 7));

    await tester.tap(find.text('Save to device'));
    await tester.pumpAndSettle();
    expect(backend.saved, ['Report (pages).pdf']);
    expect(find.text(savedMessage), findsOneWidget);
  });

  testWidgets('add password: both fields must match; the copy is not viewed',
      (tester) async {
    final viewer = await show(tester, PdfTool.protect);
    expect(viewer.renders, 0, reason: 'no page count is needed');
    expect(enabled(tester, PdfTool.protect), isFalse);

    await tester.enterText(find.widgetWithText(TextField, 'Password'), 'pw1');
    await tester.enterText(
        find.widgetWithText(TextField, 'Confirm password'), 'pw2');
    await tester.pump();
    expect(find.text("The passwords don't match"), findsOneWidget);
    expect(enabled(tester, PdfTool.protect), isFalse);

    await tester.enterText(
        find.widgetWithText(TextField, 'Confirm password'), 'pw1');
    await tester.pump();
    await tester.tap(action(PdfTool.protect));
    await tester.pumpAndSettle();
    final sent = backend.transforms.single;
    expect(sent.kind, PdfTransformKind.encrypt);
    expect((sent.password, sent.ownerPassword), ('pw1', 'pw1'));
    expect(find.text(PdfTool.protect.done), findsOneWidget);
    expect(find.text('View'), findsNothing);
  });

  testWidgets('remove password: a wrong password says so', (tester) async {
    await show(tester, PdfTool.unlock);
    backend.failWith = BridgeErrorKind.engineFailed;
    await tester.enterText(find.widgetWithText(TextField, 'Password'), 'nope');
    await tester.tap(action(PdfTool.unlock));
    await tester.pumpAndSettle();
    expect(backend.transforms.single.kind, PdfTransformKind.decrypt);
    expect(find.text(toolFailedTitle(PdfTool.unlock)), findsOneWidget);
    expect(find.textContaining('password may be wrong'), findsOneWidget);
  });

  testWidgets('a PDF that cannot be drawn cannot be rotated', (tester) async {
    await show(tester, PdfTool.rotate, previewFails: true);
    expect(find.text(previewFailedMessage), findsOneWidget);
    expect(enabled(tester, PdfTool.rotate), isFalse);
  });

  testWidgets('leaving releases the copy and deletes the result',
      (tester) async {
    await show(tester, PdfTool.repair);
    await tester.tap(action(PdfTool.repair));
    await tester.pumpAndSettle();
    expect(backend.transforms.single.kind, PdfTransformKind.rewrite);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(backend.discarded, hasLength(1));
    expect(copy.closed, 1);
  });

  test('the compressed summary says how much smaller', () {
    expect(compressedSummary(4 << 20, 1 << 20),
        'Was 4.0 MB, now 1.0 MB: 75% smaller.');
    expect(compressedSummary(100000, 99990),
        'Was 98 KB, now 98 KB: less than 1% smaller.');
    expect(compressedSummary(4096, 4096), isNull);
    expect(compressedSummary(4096, 5000), isNull);
    expect(compressedSummary(0, 0), isNull);
  });

  testWidgets('compressing sends the chosen size and shows the saving',
      (tester) async {
    await show(tester, PdfTool.compress);
    expect(find.text('Balanced'), findsOneWidget);
    expect(enabled(tester, PdfTool.compress), isTrue);

    await tester.tap(find.text('Smallest'));
    await tester.pumpAndSettle();
    await tester.tap(action(PdfTool.compress));
    await tester.pumpAndSettle();
    final sent = backend.transforms.single;
    expect(sent.kind, PdfTransformKind.compress);
    expect(sent.compressLevel, PdfCompressLevel.smallest);

    expect(find.text(PdfTool.compress.done), findsOneWidget);
    expect(find.textContaining('Was 4 KB, now 2 KB: 50% smaller.'),
        findsOneWidget);
    await tester.tap(find.text('Save to device'));
    await tester.pumpAndSettle();
    expect(backend.saved, ['Report (compressed).pdf']);
  });

  testWidgets('a copy no smaller than the original is not offered',
      (tester) async {
    backend.resultBytes = 4096;
    await show(tester, PdfTool.compress);
    await tester.tap(action(PdfTool.compress));
    await tester.pumpAndSettle();
    expect(backend.transforms.single.compressLevel, PdfCompressLevel.balanced);

    expect(find.text(notSmallerTitle), findsOneWidget);
    expect(find.text('Save to device'), findsNothing);
    expect(find.text('View'), findsNothing);
    await tester.tap(find.text('Back'));
    await tester.pumpAndSettle();
    expect(backend.discarded, hasLength(1));
    expect(action(PdfTool.compress), findsOneWidget);
  });
}
