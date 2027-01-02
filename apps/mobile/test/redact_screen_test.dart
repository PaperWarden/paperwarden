import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/widgets/tool_layouts.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/find_backend.dart';
import 'package:paperwarden/documents/pdf_tools_backend.dart';
import 'package:paperwarden/documents/redaction_marks.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/find_to_redact_screen.dart';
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
  Future<void> box(
    WidgetTester tester,
    Offset from,
    Offset to, {
    int page = 1,
  }) async {
    final drawn = find.ancestor(
      of: find.byWidgetPredicate(
        (widget) =>
            widget is Semantics &&
            (widget.properties.label ?? '').startsWith('Page $page.'),
        skipOffstage: false,
      ),
      matching: find.byKey(redactPageKey),
    );
    if (drawn.evaluate().isEmpty ||
        tester.getRect(drawn).top > tester.view.physicalSize.height / 3) {
      tester
          .state<ScrollableState>(find.byType(Scrollable).first)
          .position
          .jumpTo((page - 1) * 1000);
      await tester.pumpAndSettle();
    }
    final shown = tester.getRect(drawn);
    Offset at(Offset fraction) =>
        shown.topLeft +
        Offset(fraction.dx * shown.width, fraction.dy * shown.height);
    await tester.dragFrom(at(from), at(to) - at(from));
    await tester.pump();
  }

  test('the redacted copy is named after the original', () {
    expect(redactedFileName('Lease.pdf'), 'Lease (redacted).pdf');
    expect(redactedFileName(null), 'Document (redacted).pdf');
  });

  testWidgets('boxes drawn on two pages go to the service', (tester) async {
    final viewer = await show(tester);
    expect(viewer.drawn.first, 0);
    expect(find.text('Drag across words to hide them'), findsOneWidget);
    expect(canPress(tester, 'Black out'), isFalse);

    // A box going up and left is the same as one going down and right.
    await box(tester, const Offset(0.5, 0.3), const Offset(0.1, 0.1));
    expect(canPress(tester, 'Black out 1'), isTrue);
    await box(
      tester,
      const Offset(0.2, 0.05),
      const Offset(0.9, 0.2),
      page: 2,
    );

    await press(tester, 'Black out 2');
    final sent = backend.transforms.single;
    expect(sent.kind, PdfTransformKind.redact);
    final redaction = sent.redaction!;
    expect(redaction.pages, [1, 2]);
    expect(redaction.areas, hasLength(8));
    // Page 1's box: from about 0.1 to 0.5 across, 0.1 to 0.3 down.
    final across = redaction.areas[0] / 65535;
    final wide = redaction.areas[2] / 65535;
    expect(across, closeTo(0.1, 0.01));
    expect(wide, closeTo(0.4, 0.01));
    expect(redaction.areas[3] / 65535, closeTo(0.2, 0.01));
    expect(factOf(tester, 'Blacked out'), '2 places');
    expect(factOf(tester, 'Now pictures'), '2 pages');
    expect(factOf(tester, 'Title and author'), 'Removed');
    expect(find.text(elsewhereMessage), findsOneWidget);

    // Back keeps the boxes and deletes the result.
    await revealAndTap(tester, find.text('Back'));
    expect(backend.discarded, hasLength(1));
    await press(tester, 'Black out 2');

    await press(tester, 'Save to device');
    expect(backend.saved, ['Lease (redacted).pdf']);
    expect(find.text(savedMessage), findsOneWidget);

    // Leaving deletes the result and releases the copy.
    await goBack(tester);
    expect(backend.discarded, hasLength(2));
    expect(copy.closed, 1);
  });

  testWidgets('a drag along the page scrolls and marks nothing',
      (tester) async {
    await show(tester);
    await box(tester, const Offset(0.5, 0.6), const Offset(0.4, 0.1));
    await tester.pumpAndSettle();
    expect(canPress(tester, 'Black out'), isFalse);
  });

  testWidgets('a tap takes a box away, and undo the last one', (tester) async {
    await show(tester);
    await box(tester, const Offset(0.1, 0.1), const Offset(0.4, 0.3));
    await box(tester, const Offset(0.5, 0.5), const Offset(0.8, 0.7));
    expect(jacketButton('Black out 2'), findsOneWidget);
    // A tap outside every box changes nothing; on one, it goes.
    final page = tester.getRect(find.byKey(redactPageKey).first);
    await tester
        .tapAt(page.topLeft + Offset(page.width * 0.9, page.height * 0.95));
    await tester.pump();
    expect(jacketButton('Black out 2'), findsOneWidget);
    await tester
        .tapAt(page.topLeft + Offset(page.width * 0.2, page.height * 0.2));
    await tester.pump();
    expect(jacketButton('Black out 1'), findsOneWidget);
    await tester.tap(find.byTooltip('Undo'));
    await tester.pump();
    expect(canPress(tester, 'Black out'), isFalse);
  });

  testWidgets('a redaction holds only so many boxes', (tester) async {
    await show(tester);
    for (var i = 0; i < maxRedactions; i++) {
      await box(tester, const Offset(0.1, 0.1), const Offset(0.5, 0.2));
    }
    expect(find.text(tooManyBoxesMessage), findsNothing);
    await box(tester, const Offset(0.1, 0.1), const Offset(0.5, 0.2));
    await tester.pump();
    expect(find.text(tooManyBoxesMessage), findsOneWidget);
    expect(jacketButton('Black out $maxRedactions'), findsOneWidget);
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
    await press(tester, 'Find for me');
    expect(find.text(whatIsFoundMessage), findsOneWidget);
    await press(tester, 'Search');
    expect(finder.asked, [null]);
    expect(find.text(checkFindsMessage), findsOneWidget);
    expect(find.text(unsearchedMessage(1, 3)), findsOneWidget);
    expect(find.text('Email addresses'), findsOneWidget);
    expect(find.text('3 found'), findsOneWidget);
    expect(canPress(tester, 'Black out 3'), isTrue);

    await tester.tap(find.text('555-123-4567'));
    await tester.pump();
    await press(tester, 'Black out 2');
    // Page 1 has none, so the first page with one is shown.
    expect(viewer.drawn, contains(1));
    expect(tester.getTopLeft(find.bySemanticsLabel(RegExp('^Page 2'))).dy,
        lessThan(400));

    await press(tester, 'Black out 3');
    final sent = backend.transforms.single.redaction!;
    expect(sent.pages, [2, 3, 3]);
    // Never smaller than what was found.
    expect(sent.areas[0], lessThanOrEqualTo(6554));
    expect(sent.areas[0] + sent.areas[2], greaterThanOrEqualTo(6554 + 13107));
  });

  testWidgets('typed words are searched, and nothing found is no promise',
      (tester) async {
    await show(tester);
    await press(tester, 'Find for me');
    for (final kind in FindKind.values) {
      if (kind == FindKind.words) continue;
      await revealAndTap(tester, find.text(findKindName(kind)));
    }
    expect(canPress(tester, 'Search'), isFalse, reason: 'nothing to look for');
    final field = find.byType(TextField);
    expect(tester.widget<TextField>(field).enableSuggestions, isFalse);
    expect(tester.widget<TextField>(field).autocorrect, isFalse);
    await tester.enterText(field, ' John Smith , Acme');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(finder.asked, ['John Smith', 'Acme']);
    expect(find.text('Nothing found'), findsOneWidget);
    expect(find.text(nothingFoundMessage), findsOneWidget);
    expect(find.textContaining('Black out'), findsNothing);

    finder.failWith = BridgeErrorKind.timedOut;
    await press(tester, 'Search again');
    await press(tester, 'Search');
    expect(
        find.text(findFailureReason(BridgeErrorKind.timedOut)), findsOneWidget);
    await goBack(tester);
    expect(canPress(tester, 'Black out'), isFalse);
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
    await press(tester, 'Black out 1');
    expect(find.text("Couldn't black out this PDF"), findsOneWidget);
    expect(find.text(redactFailureReason(BridgeErrorKind.engineFailed)),
        findsOneWidget);
    await press(tester, 'Back');
    expect(jacketButton('Black out 1'), findsOneWidget);
  });

  testWidgets('leaving asks once there is a box to lose', (tester) async {
    await show(tester);
    await box(tester, const Offset(0.1, 0.1), const Offset(0.4, 0.3));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Leave without saving?'), findsOneWidget);
    await press(tester, 'Stay');
    await tester.pumpAndSettle();
    expect(jacketButton('Black out 1'), findsOneWidget);

    await tester.tap(find.byTooltip('Undo'));
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Open'), findsOneWidget);
  });
}
