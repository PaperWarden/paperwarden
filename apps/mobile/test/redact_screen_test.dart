import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/find_backend.dart';
import 'package:paperwarden/documents/pdf_tools_backend.dart';
import 'package:paperwarden/documents/redaction_marks.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/find_to_redact_screen.dart';
import 'package:paperwarden/screens/merge_screen.dart' show savedMessage;
import 'package:paperwarden/screens/pdf_tool_screen.dart'
    show pdfToolsBackendProvider;
import 'package:paperwarden/screens/redact_screen.dart';
import 'package:paperwarden/screens/viewer_screen.dart'
    show documentPickerProvider, viewerBackendProvider;
import 'package:paperwarden/src/rust/api/document.dart';
import 'package:paperwarden/src/rust/api/find.dart';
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

class _FakeFind implements FindBackend {
  final asked = <String?>[];
  BridgeErrorKind? failWith;
  PdfFindings findings = const PdfFindings(
    pageCount: 3,
    pagesWithoutText: 0,
    more: false,
    finds: [],
  );

  @override
  Future<PdfFindings> find(
    String path,
    ViewerCancel cancel, {
    String? words,
  }) async {
    asked.add(words);
    final kind = failWith;
    if (kind != null) throw BridgeError(kind: kind, message: 'test');
    return findings;
  }
}

PdfFind _find(int page, FindKind kind, String text, List<int> areas) => PdfFind(
      page: page,
      kind: kind,
      text: text,
      areas: Uint16List.fromList(areas),
    );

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

void main() {
  late ui.Image image;
  late _FakeBackend backend;
  late _FakeCopy copy;
  late _FakeFind finder;

  setUpAll(() async {
    image = await createTestImage(width: 600, height: 800);
  });

  setUp(() {
    backend = _FakeBackend();
    finder = _FakeFind();
    copy = _FakeCopy('/private/picked/lease.pdf');
  });

  Future<_Viewer> show(
    WidgetTester tester, {
    int pages = 3,
    bool fail = false,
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
        findBackendProvider.overrideWithValue(finder),
        documentPickerProvider.overrideWithValue(_QueuePicker([picked])),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const RedactScreen()),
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

  /// Drags a box on the page from [from] to [to], fractions of the page,
  /// in one quick movement, as a finger does: the list around the page must
  /// not take it for a scroll.
  Future<void> box(WidgetTester tester, Offset from, Offset to) async {
    final page = tester.getRect(find.byKey(redactPageKey));
    Offset at(Offset fraction) =>
        page.topLeft +
        Offset(fraction.dx * page.width, fraction.dy * page.height);
    await tester.dragFrom(at(from), at(to) - at(from));
    await tester.pump();
  }

  FilledButton redactButton(WidgetTester tester) =>
      tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Redact'));

  test('the redacted copy is named after the original', () {
    expect(redactedFileName('Lease.pdf'), 'Lease (redacted).pdf');
    expect(redactedFileName(null), 'Document (redacted).pdf');
    expect(redactedSummary(1, 1), startsWith('1 box blacked out on 1 page.'));
    expect(
        redactedSummary(3, 2), startsWith('3 boxes blacked out on 2 pages.'));
  });

  testWidgets('boxes drawn on two pages go to the service', (tester) async {
    final viewer = await show(tester);
    expect(viewer.drawn, [0]);
    expect(find.text(howRedactionWorksMessage), findsOneWidget);
    expect(find.text('No boxes yet'), findsOneWidget);
    expect(redactButton(tester).onPressed, isNull);

    // A box going up and left is the same as one going down and right.
    await box(tester, const Offset(0.5, 0.6), const Offset(0.1, 0.1));
    expect(find.text('1 box on 1 page'), findsOneWidget);
    await tester.tap(find.byTooltip('Next page'));
    await tester.pumpAndSettle();
    expect(find.text('Page 2 of 3'), findsOneWidget);
    await box(tester, const Offset(0.2, 0.2), const Offset(0.9, 0.95));
    expect(find.text('2 boxes on 2 pages'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, 'Redact'));
    await tester.pumpAndSettle();
    final sent = backend.transforms.single;
    expect(sent.kind, PdfTransformKind.redact);
    final redaction = sent.redaction!;
    expect(redaction.pages, [1, 2]);
    expect(redaction.areas, hasLength(8));
    // Page 1's box: from about 0.1 to 0.5 across, 0.1 to 0.6 down.
    final across = redaction.areas[0] / 65535;
    final wide = redaction.areas[2] / 65535;
    expect(across, closeTo(0.1, 0.01));
    expect(wide, closeTo(0.4, 0.01));
    expect(redaction.areas[3] / 65535, closeTo(0.5, 0.01));
    expect(find.text('Your redacted PDF is ready'), findsOneWidget);
    expect(find.textContaining(redactedSummary(2, 2)), findsOneWidget);
    expect(find.text(elsewhereMessage), findsOneWidget);

    await tester.tap(find.text('Save to device'));
    await tester.pumpAndSettle();
    expect(backend.saved, ['Lease (redacted).pdf']);
    expect(find.text(savedMessage), findsOneWidget);

    // Back keeps the boxes and deletes the result; leaving releases the
    // copy.
    await tester.tap(find.widgetWithText(TextButton, 'Back'));
    await tester.pumpAndSettle();
    expect(backend.discarded, hasLength(1));
    expect(find.text('2 boxes on 2 pages'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(copy.closed, 1);
  });

  testWidgets('a tap takes a box away, and undo the last one', (tester) async {
    await show(tester);
    await box(tester, const Offset(0.1, 0.1), const Offset(0.4, 0.3));
    await box(tester, const Offset(0.5, 0.5), const Offset(0.8, 0.7));
    expect(find.text('2 boxes on 1 page'), findsOneWidget);
    // A tap outside every box changes nothing; on one, it goes.
    final page = tester.getRect(find.byKey(redactPageKey));
    await tester
        .tapAt(page.topLeft + Offset(page.width * 0.9, page.height * 0.95));
    await tester.pump();
    expect(find.text('2 boxes on 1 page'), findsOneWidget);
    await tester
        .tapAt(page.topLeft + Offset(page.width * 0.2, page.height * 0.2));
    await tester.pump();
    expect(find.text('1 box on 1 page'), findsOneWidget);
    await tester.tap(find.text('Undo'));
    await tester.pump();
    expect(find.text('No boxes yet'), findsOneWidget);
    expect(redactButton(tester).onPressed, isNull);
  });

  testWidgets('a redaction holds only so many boxes', (tester) async {
    await show(tester);
    for (var i = 0; i < maxRedactions; i++) {
      await box(tester, const Offset(0.1, 0.1), const Offset(0.3, 0.3));
    }
    expect(find.text(tooManyBoxesMessage), findsNothing);
    await box(tester, const Offset(0.1, 0.1), const Offset(0.3, 0.3));
    await tester.pump();
    expect(find.text(tooManyBoxesMessage), findsOneWidget);
    expect(find.text('$maxRedactions boxes on 1 page'), findsOneWidget);
  });

  testWidgets('chosen finds become boxes on their pages', (tester) async {
    final viewer = await show(tester);
    finder.findings = PdfFindings(
      pageCount: 3,
      pagesWithoutText: 1,
      more: false,
      finds: [
        _find(2, FindKind.email, 'jo@example.com', [6554, 6554, 13107, 3277]),
        _find(2, FindKind.phone, '555-123-4567', [0, 0, 100, 100]),
        // One find over two lines has two boxes.
        _find(3, FindKind.email, 'a@b.org', [1, 2, 3, 4, 5, 6, 7, 8]),
      ],
    );
    await tester.tap(find.text('Find text to redact'));
    await tester.pumpAndSettle();
    expect(find.text(whatIsFoundMessage), findsOneWidget);
    await tester.tap(find.text(findSensitiveLabel));
    await tester.pumpAndSettle();
    expect(finder.asked, [null]);
    expect(find.text(checkFindsMessage), findsOneWidget);
    expect(find.text(unsearchedMessage(1, 3)), findsOneWidget);
    expect(find.text('Email addresses (2)'), findsOneWidget);
    expect(find.text('Mark 3 for redaction'), findsOneWidget);

    await tester.tap(find.text('555-123-4567'));
    await tester.pump();
    await tester.tap(find.text('Mark 2 for redaction'));
    await tester.pumpAndSettle();
    expect(find.text('3 boxes on 2 pages'), findsOneWidget);
    // Page 1 has none, so the first page with one is shown.
    expect(viewer.drawn.last, 1);

    await tester.tap(find.widgetWithText(FilledButton, 'Redact'));
    await tester.pumpAndSettle();
    final sent = backend.transforms.single.redaction!;
    expect(sent.pages, [2, 3, 3]);
    // Never smaller than what was found.
    expect(sent.areas[0], lessThanOrEqualTo(6554));
    expect(sent.areas[0] + sent.areas[2], greaterThanOrEqualTo(6554 + 13107));
  });

  testWidgets('typed words are searched, and nothing found is no promise',
      (tester) async {
    await show(tester);
    await tester.tap(find.text('Find text to redact'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Search'));
    await tester.pumpAndSettle();
    expect(finder.asked, isEmpty, reason: 'no words to look for');
    await tester.enterText(find.byType(TextField), ' John Smith ');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(finder.asked, ['John Smith']);
    expect(find.text(nothingFoundMessage), findsOneWidget);
    expect(find.textContaining('for redaction'), findsNothing);

    finder.failWith = BridgeErrorKind.timedOut;
    await tester.tap(find.byTooltip('Search'));
    await tester.pumpAndSettle();
    expect(
        find.text(findFailureReason(BridgeErrorKind.timedOut)), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('No boxes yet'), findsOneWidget);
  });

  testWidgets('an unreadable PDF says so', (tester) async {
    await show(tester, fail: true);
    expect(find.text("Couldn't open this PDF"), findsOneWidget);
    expect(find.text(redactFailureReason(BridgeErrorKind.refused)),
        findsOneWidget);
  });

  testWidgets('a failed redaction goes back to the boxes', (tester) async {
    backend.failWith = BridgeErrorKind.engineFailed;
    await show(tester);
    await box(tester, const Offset(0.1, 0.1), const Offset(0.4, 0.3));
    await tester.tap(find.widgetWithText(FilledButton, 'Redact'));
    await tester.pumpAndSettle();
    expect(find.text("Couldn't redact this PDF"), findsOneWidget);
    expect(find.text(redactFailureReason(BridgeErrorKind.engineFailed)),
        findsOneWidget);
    await tester.tap(find.widgetWithText(OutlinedButton, 'Back'));
    await tester.pumpAndSettle();
    expect(find.text('1 box on 1 page'), findsOneWidget);
  });
}
