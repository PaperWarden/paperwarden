import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/document_copy.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/find_backend.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/papers_screen.dart';
import 'package:paperwarden/screens/viewer_screen.dart';
import 'package:paperwarden/src/rust/api/document.dart';
import 'package:paperwarden/src/rust/api/find.dart';
import 'package:paperwarden/src/rust/api/probe.dart';
import 'package:paperwarden/theme/app_theme.dart';
import 'package:paperwarden/widgets/document_notices.dart';
import 'package:paperwarden/documents/pdf_tools_backend.dart';
import 'package:paperwarden/screens/pdf_tool_screen.dart'
    show pdfToolsBackendProvider;
import 'package:paperwarden/src/rust/api/transform.dart';
import 'package:paperwarden/widgets/document_pages.dart';
import 'package:paperwarden/widgets/jacket.dart';

import 'jacket_helpers.dart';

/// A rendered page that records its release.
class FakePage extends PageImage {
  FakePage(ui.Image image, {required super.pageCount, super.text = ''})
      : super(image: image);

  bool disposed = false;

  @override
  void dispose() {
    disposed = true;
    super.dispose();
  }
}

/// The counter under the pages.
Finder _at(int page, int of) => find.text('$page of $of');

BridgeError _error(BridgeErrorKind kind) =>
    BridgeError(kind: kind, message: 'test');

/// Waits for [cancel], then fails like the core does.
Future<T> _untilCancelled<T>(ViewerCancel cancel) {
  final stopped = Completer<T>();
  cancel
      .onCancel(() => stopped.completeError(_error(BridgeErrorKind.cancelled)));
  return stopped.future;
}

class FakeBackend implements ViewerBackend {
  FakeBackend({
    DocumentCheck? check,
    this.onCheck,
    this.onRender,
    this.pageCount = 3,
  }) : _check = check ?? const DocumentCheck(notices: []);

  final DocumentCheck _check;
  final Future<DocumentCheck> Function(ViewerCancel cancel)? onCheck;
  final Future<PageImage>? Function(int page, ViewerCancel cancel)? onRender;
  final int pageCount;

  late ui.Image image;
  final rendered = <FakePage>[];
  final requested = <int>[];

  /// The width each request asked for.
  final widths = <int>[];
  final cancels = <int, ViewerCancel>{};

  @override
  Future<DocumentCheck> check(String path, ViewerCancel cancel) =>
      onCheck?.call(cancel) ?? Future.value(_check);

  @override
  Future<PageImage> render(
    String path, {
    required int page,
    required int maxWidth,
    required int maxHeight,
    required ViewerCancel cancel,
  }) {
    expect(maxWidth * maxHeight, lessThanOrEqualTo(maxRenderPixels));
    requested.add(page);
    widths.add(maxWidth);
    cancels[page] = cancel;
    final custom = onRender?.call(page, cancel);
    if (custom != null) return custom;
    final result = FakePage(
      image.clone(),
      pageCount: pageCount,
      text: 'Text of page ${page + 1}',
    );
    rendered.add(result);
    return Future.value(result);
  }
}

class FakeFinder implements FindBackend {
  FakeFinder(this.onFind);

  final Future<PdfFindings> Function(ViewerCancel cancel) onFind;
  final asked = <String?>[];

  @override
  Future<PdfFindings> find(String path, ViewerCancel cancel, {String? words}) {
    asked.add(words);
    return onFind(cancel);
  }
}

PdfFindings _findings(List<int> pages, {int without = 0}) => PdfFindings(
      pageCount: 3,
      pagesWithoutText: without,
      more: false,
      finds: [
        for (final page in pages)
          PdfFind(
            page: page,
            kind: FindKind.words,
            text: 'rent',
            areas: Uint16List.fromList([6553, 6553, 13107, 3276]),
          ),
      ],
    );

void main() {
  late ui.Image image;
  late ui.Image landscape;

  setUpAll(() async {
    image = await createTestImage(width: 60, height: 80);
    landscape = await createTestImage(width: 160, height: 90);
  });

  Future<FakeBackend> show(
    WidgetTester tester,
    FakeBackend backend, {
    ThemeData? theme,
    FindBackend? finder,
  }) async {
    backend.image = image;
    await tester.pumpWidget(ProviderScope(
      overrides: [
        viewerBackendProvider.overrideWithValue(backend),
        if (finder != null) findBackendProvider.overrideWithValue(finder),
      ],
      child: MaterialApp(
        theme: theme ?? AppTheme.light(),
        home: const ViewerScreen(path: '/private/copy.pdf', name: 'Report.pdf'),
      ),
    ));
    return backend;
  }

  testWidgets('loading: the file is checked first, with a way to stop',
      (tester) async {
    final checking = Completer<DocumentCheck>();
    final backend =
        await show(tester, FakeBackend(onCheck: (_) => checking.future));

    expect(find.text(openingLabel), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.widgetWithText(PageButton, 'Cancel'), findsOneWidget);
    expect(backend.requested, isEmpty,
        reason: 'nothing renders before the check');

    checking.complete(const DocumentCheck(notices: []));
    await tester.pumpAndSettle();
    // Page 1 first, then the next pages ahead of the reader.
    expect(backend.requested, [0, 1, 2]);
  });

  testWidgets('Find is offered only where its service exists', (tester) async {
    await show(tester, FakeBackend());
    await tester.pumpAndSettle();
    expect(
      find.byTooltip('Find in this PDF'),
      defaultTargetPlatform == TargetPlatform.iOS
          ? findsNothing
          : findsOneWidget,
    );
  },
      variant: const TargetPlatformVariant(
          {TargetPlatform.android, TargetPlatform.iOS}));

  Future<void> findWords(WidgetTester tester, String words) async {
    await tester.tap(find.byTooltip('Find in this PDF'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), words);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump();
  }

  testWidgets('find: steps through the matches and scrolls to them',
      (tester) async {
    final finder = FakeFinder((_) async => _findings([1, 3]));
    await show(tester, FakeBackend(), finder: finder);
    await tester.pumpAndSettle();
    await findWords(tester, ' rent ');
    await tester.pumpAndSettle();

    expect(finder.asked, ['rent']);
    expect(find.text('1 of 2'), findsOneWidget);
    double offset() => tester
        .state<ScrollableState>(find.descendant(
          of: find.byType(CustomScrollView),
          matching: find.byType(Scrollable),
        ))
        .position
        .pixels;
    final start = offset();
    await tester.tap(find.byTooltip('Next'));
    await tester.pumpAndSettle();
    expect(find.text('2 of 2'), findsOneWidget);
    expect(offset(), greaterThan(start));
    await tester.tap(find.byTooltip('Next'));
    await tester.pumpAndSettle();
    expect(find.text('1 of 2'), findsOneWidget);
    expect(offset(), start);
    await tester.tap(find.byTooltip('Previous'));
    await tester.pumpAndSettle();
    expect(find.text('2 of 2'), findsOneWidget);
  });

  testWidgets('find: the keyboard does not learn the words', (tester) async {
    await show(tester, FakeBackend(),
        finder: FakeFinder((_) async => _findings([1])));
    await tester.pumpAndSettle();
    await findWords(tester, 'rent');
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.autocorrect, isFalse);
    expect(field.enableSuggestions, isFalse);
    expect(field.enableIMEPersonalizedLearning, isFalse);
  });

  testWidgets('find: Back closes the find bar, not the document',
      (tester) async {
    late ViewerCancel searching;
    final finder = FakeFinder((cancel) {
      searching = cancel;
      return _untilCancelled(cancel);
    });
    await show(tester, FakeBackend(), finder: finder);
    await tester.pumpAndSettle();
    await findWords(tester, 'rent');
    expect(find.text('Searching…'), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(searching.isCancelled, isTrue);
    expect(find.text('Report'), findsOneWidget);
    expect(_at(1, 3), findsOneWidget);
  });

  final outcomes = <String, Future<PdfFindings> Function(ViewerCancel)>{
    'Not found in this PDF.': (_) async => _findings([], without: 1),
    'This PDF has no text to search, as in a scan.': (_) async =>
        _findings([], without: 3),
    'This took too long and was stopped.': (_) async =>
        throw _error(BridgeErrorKind.timedOut),
    'Something went wrong while searching.': (_) async =>
        throw _error(BridgeErrorKind.engineFailed),
  };
  for (final MapEntry(key: says, value: onFind) in outcomes.entries) {
    testWidgets('find: says "$says"', (tester) async {
      await show(tester, FakeBackend(), finder: FakeFinder(onFind));
      await tester.pumpAndSettle();
      await findWords(tester, 'rent');
      await tester.pumpAndSettle();
      expect(find.text(says), findsOneWidget);
    });
  }

  group('zoom', () {
    // A phone: the page is 320 wide and 427 high at first.
    Future<FakeBackend> onPhone(WidgetTester tester,
        {FakeBackend? backend, FindBackend? finder}) async {
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final shown =
          await show(tester, backend ?? FakeBackend(), finder: finder);
      await tester.pumpAndSettle();
      return shown;
    }

    Rect page(WidgetTester tester) =>
        tester.getRect(find.byType(RawImage).first);

    /// Where on the first page [at] is, in fractions of the page.
    Offset under(WidgetTester tester, Offset at) {
      final rect = page(tester);
      return Offset(
        (at.dx - rect.left) / rect.width,
        (at.dy - rect.top) / rect.height,
      );
    }

    void expectNear(Offset actual, Offset expected) {
      expect(actual.dx, closeTo(expected.dx, 0.01));
      expect(actual.dy, closeTo(expected.dy, 0.01));
    }

    Future<void> doubleTap(WidgetTester tester, Offset at) async {
      await tester.tapAt(at);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tapAt(at);
      await tester.pumpAndSettle();
    }

    testWidgets('a pinch enlarges what is between the fingers', (tester) async {
      await onPhone(tester);
      final before = page(tester);
      const middle = Offset(200, 300);
      final spot = under(tester, middle);

      final one = await tester.startGesture(middle - const Offset(40, 0));
      final two = await tester.startGesture(middle + const Offset(40, 0));
      for (var i = 0; i < 10; i++) {
        await one.moveBy(const Offset(-4, 0));
        await two.moveBy(const Offset(4, 0));
        await tester.pump(const Duration(milliseconds: 16));
        expectNear(under(tester, middle), spot);
      }
      expect(page(tester).width, closeTo(before.width * 2, 8));

      // Both fingers together move the pages, up and sideways at once.
      for (var i = 0; i < 5; i++) {
        await one.moveBy(const Offset(-10, -10));
        await two.moveBy(const Offset(-10, -10));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expectNear(under(tester, middle - const Offset(50, 50)), spot);
      await one.up();
      await two.up();
      await tester.pumpAndSettle();
      expectNear(under(tester, middle - const Offset(50, 50)), spot);
    });

    testWidgets('a pinch goes no smaller than the screen or past the limit',
        (tester) async {
      await onPhone(tester);
      final before = page(tester);
      Future<void> pinch(double from, double to) async {
        const middle = Offset(180, 300);
        final one = await tester.startGesture(middle - Offset(from, 0));
        final two = await tester.startGesture(middle + Offset(from, 0));
        for (var i = 0; i < 10; i++) {
          await one.moveBy(Offset((from - to) / 10, 0));
          await two.moveBy(Offset((to - from) / 10, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await one.up();
        await two.up();
        await tester.pumpAndSettle();
      }

      await pinch(100, 20);
      expect(page(tester), before);
      await pinch(10, 150);
      expect(page(tester).width, closeTo(before.width * maxZoom, 0.1));
      await pinch(150, 10);
      expect(page(tester).width, closeTo(before.width, 0.1));
      expect(page(tester).left, before.left);
    });

    testWidgets('a double tap enlarges that place, and another goes back',
        (tester) async {
      await onPhone(tester);
      final before = page(tester);
      const at = Offset(250, 350);
      final spot = under(tester, at);
      await doubleTap(tester, at);
      expect(page(tester).width, closeTo(before.width * doubleTapZoom, 0.1));
      expectNear(under(tester, at), spot);
      await doubleTap(tester, at);
      expect(page(tester).width, closeTo(before.width, 0.1));
    });

    testWidgets('the buttons do it without gestures', (tester) async {
      await onPhone(tester);
      final before = page(tester).width;
      IconButton button(IconData icon) =>
          tester.widget(find.widgetWithIcon(IconButton, icon));
      expect(button(Icons.zoom_out).onPressed, isNull);

      await tester.tap(find.byTooltip('Zoom in'));
      await tester.pumpAndSettle();
      expect(page(tester).width, closeTo(before * zoomStep, 0.1));
      await tester.tap(find.byTooltip('Zoom out'));
      await tester.pumpAndSettle();
      expect(page(tester).width, closeTo(before, 0.1));
      expect(button(Icons.zoom_out).onPressed, isNull);

      // Quick presses add up.
      for (var i = 0; i < 6; i++) {
        await tester.tap(find.byTooltip('Zoom in'));
        await tester.pump(const Duration(milliseconds: 30));
      }
      await tester.pumpAndSettle();
      expect(page(tester).width, closeTo(before * maxZoom, 0.1));
      expect(button(Icons.zoom_in).onPressed, isNull);
    });

    testWidgets('enlarged pages move sideways, and only then', (tester) async {
      await onPhone(tester);
      final left = page(tester).left;
      await tester.dragFrom(const Offset(180, 300), const Offset(-80, 0));
      await tester.pumpAndSettle();
      expect(page(tester).left, left);

      await doubleTap(tester, const Offset(180, 300));
      final enlarged = page(tester).left;
      await tester.dragFrom(const Offset(180, 300), const Offset(-80, 0));
      await tester.pumpAndSettle();
      expect(page(tester).left, lessThan(enlarged - 40));
      final top = page(tester).top;
      await tester.dragFrom(const Offset(180, 400), const Offset(0, -80));
      await tester.pumpAndSettle();
      expect(page(tester).top, lessThan(top - 40));
    });

    testWidgets('only pages on screen get a sharper picture, for as long',
        (tester) async {
      final backend = await onPhone(tester, backend: FakeBackend(pageCount: 9));
      final usual = backend.widths.first;
      expect(backend.widths.toSet(), {usual});
      final asked = backend.widths.length;

      await doubleTap(tester, const Offset(180, 300));
      final sharp = [
        for (final (i, width) in backend.widths.indexed)
          if (width > usual) (backend.requested[i], backend.rendered[i]),
      ];
      expect(backend.widths.length, greaterThan(asked));
      expect(sharp, isNotEmpty);
      expect(sharp.map((one) => one.$1), everyElement(lessThan(2)));
      expect(sharp.map((one) => one.$2.disposed), everyElement(isFalse));

      await doubleTap(tester, const Offset(180, 300));
      expect(sharp.map((one) => one.$2.disposed), everyElement(isTrue));
      expect(backend.rendered.first.disposed, isFalse);
    });

    testWidgets('the sharper picture keeps within its size', (tester) async {
      final backend = await onPhone(tester);
      final store = PageStore(
        backend: backend,
        path: '',
        box: (4000, 4096),
        pageCount: 1,
        first: FakePage(image.clone(), pageCount: 1),
      );
      addTearDown(store.dispose);
      expect(sharpBoxFor(store, maxZoom), isNull,
          reason: 'already as sharp as allowed');
      final phone = PageStore(
        backend: backend,
        path: '',
        box: (984, 4096),
        pageCount: 1,
        first: FakePage(image.clone(), pageCount: 1),
      );
      addTearDown(phone.dispose);
      expect(sharpBoxFor(phone, 1), isNull);
      expect(sharpBoxFor(phone, 2)!.$1, 1968);
      final (width, height) = sharpBoxFor(phone, maxZoom)!;
      expect(width * height, lessThanOrEqualTo(maxSharpPixels));
    });

    testWidgets('a sharper picture that fails leaves the usual one',
        (tester) async {
      var usual = 0;
      late final FakeBackend backend;
      backend = FakeBackend(onRender: (page, _) {
        final width = backend.widths.last;
        if (usual == 0) usual = width;
        return width > usual
            ? Future.error(_error(BridgeErrorKind.timedOut))
            : null;
      });
      await onPhone(tester, backend: backend);
      await doubleTap(tester, const Offset(180, 300));
      final asked = backend.requested.length;
      await tester.pumpAndSettle();
      expect(find.byType(RawImage), findsWidgets);
      expect(find.text(pageFailed), findsNothing);
      expect(backend.requested.length, asked, reason: 'not tried for ever');
    });

    testWidgets('the counter names the page on screen, and the arrows work',
        (tester) async {
      await onPhone(tester);
      await doubleTap(tester, const Offset(180, 200));
      // Page 1 is now higher than the screen. Its lower part is still page 1.
      await tester.dragFrom(const Offset(180, 500), const Offset(0, -300));
      await tester.pumpAndSettle();
      expect(_at(1, 3), findsOneWidget);
      for (final shown in [2, 3]) {
        await tester.tap(find.byTooltip('Next page'));
        await tester.pumpAndSettle();
        expect(_at(shown, 3), findsOneWidget);
      }
      for (final shown in [2, 1]) {
        await tester.tap(find.byTooltip('Previous page'));
        await tester.pumpAndSettle();
        expect(_at(shown, 3), findsOneWidget);
      }
    });

    testWidgets('find brings the match into view when enlarged',
        (tester) async {
      await onPhone(tester, finder: FakeFinder((_) async => _findings([1, 3])));
      await doubleTap(tester, const Offset(340, 300));
      await findWords(tester, 'rent');
      await tester.pumpAndSettle();
      // The match is at 10 to 30 % of the page's width, 10 to 15 % down.
      final rect = page(tester);
      final middle = rect.left + 0.2 * rect.width;
      expect(middle, inInclusiveRange(0, 360));
      expect(rect.top + 0.12 * rect.height, inInclusiveRange(0, 780));
    });

    testWidgets('notices keep to the screen and the pinched place still holds',
        (tester) async {
      await onPhone(
        tester,
        backend: FakeBackend(
          check: const DocumentCheck(notices: [DocumentNotice.repaired]),
        ),
      );
      final width = tester.getSize(find.byType(DocumentNotices)).width;
      const at = Offset(180, 500);
      final spot = under(tester, at);
      await doubleTap(tester, at);
      expectNear(under(tester, at), spot);
      await tester.dragFrom(at, const Offset(0, 900));
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byType(DocumentNotices)).width, width);
    });
  });

  testWidgets('refused: the refusal shows and nothing renders', (tester) async {
    final backend = await show(
      tester,
      FakeBackend(
        check: const DocumentCheck(
          refusal: RefusalReason.expandsTooMuch,
          notices: [],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text(refusedTitle), findsOneWidget);
    expect(
        find.text(refusalReason(RefusalReason.expandsTooMuch)), findsOneWidget);
    expect(find.text(refusedFooter), findsOneWidget);
    expect(find.byType(JacketBar), findsNothing);
    expect(backend.requested, isEmpty);
  });

  group('a PDF with a password', () {
    late _FakeTools tools;
    late FakeBackend backend;

    Future<void> open(WidgetTester tester) async {
      tools = _FakeTools();
      var checks = 0;
      backend = FakeBackend(
        onCheck: (_) async => DocumentCheck(
          refusal: checks++ == 0 ? RefusalReason.passwordRequired : null,
          notices: const [],
        ),
      )..image = image;
      await tester.pumpWidget(ProviderScope(
        overrides: [
          viewerBackendProvider.overrideWithValue(backend),
          pdfToolsBackendProvider.overrideWithValue(tools),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const ViewerScreen(path: '/private/copy.pdf', name: 'A.pdf'),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('This paper has a password'), findsOneWidget);
      expect(backend.requested, isEmpty);
      expect(canPress(tester, 'Open paper'), isFalse);
    }

    Future<void> type(WidgetTester tester, String password) async {
      await tester.enterText(find.byType(TextField), password);
      await tester.pump();
      await press(tester, 'Open paper');
    }

    testWidgets('opens with it, and the open copy goes when it closes',
        (tester) async {
      await open(tester);
      await type(tester, 'rent');
      expect(tools.asked, [(PdfTransformKind.decrypt, 'rent')]);
      expect(_at(1, 3), findsOneWidget);
      // What the other tools make of it would have no password.
      expect(find.byTooltip('More'), findsNothing);
      expect(tools.discarded, 0);
      await tester.pumpWidget(const SizedBox());
      expect(tools.discarded, 1);
    });

    testWidgets('a wrong one is forgotten and asked for again', (tester) async {
      await open(tester);
      tools.failWith = BridgeErrorKind.engineFailed;
      await type(tester, 'nope');
      expect(find.text('That password is not right.'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty,
      );
      expect(backend.requested, isEmpty);
      tools.failWith = BridgeErrorKind.timedOut;
      await type(tester, 'rent');
      expect(
        find.text(failureReason(BridgeErrorKind.timedOut)),
        findsOneWidget,
      );
    });
  });

  testWidgets('notices: shown above the first page only', (tester) async {
    await show(
      tester,
      FakeBackend(
        check: const DocumentCheck(
          notices: [DocumentNotice.repaired, DocumentNotice.scripts],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(DocumentNotices), findsOneWidget);
    expect(find.text(repairedTitle), findsOneWidget);
    expect(find.text(notRunTitle), findsOneWidget);
    final notices = tester.getRect(find.byType(DocumentNotices));
    final page = tester.getRect(find.byType(RawImage));
    expect(notices.bottom, lessThanOrEqualTo(page.top));

    await tester.tap(find.byTooltip('Next page'));
    await tester.pumpAndSettle();
    expect(find.byType(DocumentNotices), findsNothing);
  });

  testWidgets('rendered: pages, a page count and navigation without gestures',
      (tester) async {
    final semantics = tester.ensureSemantics();
    final backend = await show(tester, FakeBackend());
    await tester.pumpAndSettle();

    expect(find.text('Report'), findsOneWidget);
    expect(_at(1, 3), findsOneWidget);
    expect(find.byType(RawImage), findsOneWidget);
    final first = tester.getSemantics(find.byType(RawImage));
    expect(first.value, 'Text of page 1');

    final previous = tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.chevron_left),
    );
    expect(previous.onPressed, isNull);
    await tester.tap(find.byTooltip('Next page'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Next page'));
    await tester.pumpAndSettle();

    expect(_at(3, 3), findsOneWidget);
    expect(backend.requested, [0, 1, 2]);
    final next = tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.chevron_right),
    );
    expect(next.onPressed, isNull);
    semantics.dispose();
  });

  testWidgets('a page without text says so to screen readers', (tester) async {
    final semantics = tester.ensureSemantics();
    await show(
      tester,
      FakeBackend(
        pageCount: 1,
        onRender: (_, __) =>
            Future.value(FakePage(image.clone(), pageCount: 1)),
      ),
    );
    await tester.pumpAndSettle();

    final page = tester.getSemantics(find.byType(RawImage));
    expect(page.value, noPageText);
    semantics.dispose();
  });

  testWidgets('far pages release their pixels; near ones are kept',
      (tester) async {
    final backend = await show(tester, FakeBackend(pageCount: 12));
    await tester.pumpAndSettle();
    final first = backend.rendered.first;
    final kept = PageStore.keepAhead + PageStore.keepBehind + 1;

    for (var i = 0; i < 8; i++) {
      await tester.tap(find.byTooltip('Next page'));
      await tester.pumpAndSettle();
    }

    expect(_at(9, 12), findsOneWidget);
    expect(first.disposed, isTrue);
    final held = backend.rendered.where((page) => !page.disposed);
    expect(held.length, lessThanOrEqualTo(kept));

    // Going back one page shows it at once: it was kept, not drawn again.
    final drawn = backend.requested.length;
    await tester.tap(find.byTooltip('Previous page'));
    await tester.pumpAndSettle();
    expect(_at(8, 12), findsOneWidget);
    expect(backend.requested, hasLength(drawn));
  });

  for (final name in ['portrait', 'landscape']) {
    testWidgets(
        '$name pages: Next reaches page N of N, then Previous leaves it',
        (tester) async {
      // A phone screen: 360x780 dp.
      tester.view.physicalSize = const Size(1080, 2340);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final backend = FakeBackend(pageCount: 12);
      backend.image = name == 'portrait' ? image : landscape;
      await tester.pumpWidget(ProviderScope(
        overrides: [viewerBackendProvider.overrideWithValue(backend)],
        child: MaterialApp(
          theme: AppTheme.light(),
          home:
              const ViewerScreen(path: '/private/copy.pdf', name: 'Report.pdf'),
        ),
      ));
      await tester.pumpAndSettle();

      IconButton button(String tooltip) =>
          tester.widget<IconButton>(find.ancestor(
              of: find.byTooltip(tooltip), matching: find.byType(IconButton)));

      // Each tap moves the counter on by one, up to the last page.
      for (var page = 2; page <= 12; page++) {
        await tester.tap(find.byTooltip('Next page'));
        await tester.pumpAndSettle();
        final counter = tester
            .widget<Text>(find.textContaining(RegExp(r'^\d+ of 12$')))
            .data!;
        final shown = int.parse(counter.split(' ').first);
        expect(shown, anyOf(page, 12));
        if (shown == 12) break;
      }
      expect(_at(12, 12), findsWidgets);
      expect(button('Next page').onPressed, isNull);

      // Going back from the end moves the list and the counter.
      await tester.tap(find.byTooltip('Previous page'));
      await tester.pumpAndSettle();
      expect(button('Next page').onPressed, isNotNull);
      expect(_at(12, 12), findsNothing);
    });
  }

  testWidgets('pages are one continuous scroll', (tester) async {
    final backend = await show(tester, FakeBackend(pageCount: 4));
    await tester.pumpAndSettle();

    await tester.drag(find.byType(CustomScrollView), const Offset(0, -1500));
    await tester.pumpAndSettle();

    expect(_at(2, 4), findsOneWidget);
    expect(backend.requested.toSet(), {0, 1, 2, 3});
  });

  testWidgets('cancelled: stopping while opening', (tester) async {
    await show(tester, FakeBackend(onCheck: _untilCancelled));

    await tester.tap(find.widgetWithText(PageButton, 'Cancel'));
    await tester.pumpAndSettle();

    expect(find.text(cancelledTitle), findsOneWidget);
    expect(find.text(cancelledBody), findsOneWidget);
  });

  testWidgets('a page can be stopped while drawing and shown again',
      (tester) async {
    var hold = true;
    late FakeBackend backend;
    backend = await show(
      tester,
      FakeBackend(
        onRender: (page, cancel) =>
            page == 1 && hold ? _untilCancelled<PageImage>(cancel) : null,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Next page'));
    // The spinner never settles; let the page turn finish.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('Drawing page 2 of 3…'), findsOneWidget);
    await tester.ensureVisible(find.widgetWithText(PageButton, 'Cancel'));
    await tester.tap(find.widgetWithText(PageButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(find.text(pageCancelled), findsOneWidget);
    expect(backend.cancels[1]!.isCancelled, isTrue);

    hold = false;
    await tester.ensureVisible(find.widgetWithText(PageButton, 'Show page'));
    await tester.tap(find.widgetWithText(PageButton, 'Show page'));
    await tester.pumpAndSettle();
    expect(find.byType(RawImage), findsOneWidget);
  });

  for (final kind in [
    BridgeErrorKind.unreadable,
    BridgeErrorKind.timedOut,
    BridgeErrorKind.engineFailed,
    BridgeErrorKind.refused,
  ]) {
    testWidgets('failed: ${kind.name} while drawing the first page',
        (tester) async {
      await show(
        tester,
        FakeBackend(onRender: (_, __) => Future.error(_error(kind))),
      );
      await tester.pumpAndSettle();

      expect(find.text(failedTitle), findsOneWidget);
      expect(find.text(failureReason(kind)), findsOneWidget);
      expect(find.byType(RawImage), findsNothing);
    });
  }

  testWidgets('a later page that fails can be tried again', (tester) async {
    var fail = true;
    await show(
      tester,
      FakeBackend(
        onRender: (page, _) => page == 1 && fail
            ? Future.error(_error(BridgeErrorKind.engineFailed))
            : null,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Next page'));
    await tester.pumpAndSettle();
    expect(find.text(pageFailed), findsOneWidget);

    fail = false;
    await tester.ensureVisible(find.widgetWithText(PageButton, 'Try again'));
    await tester.tap(find.widgetWithText(PageButton, 'Try again'));
    await tester.pumpAndSettle();
    expect(find.byType(RawImage), findsOneWidget);
  });

  testWidgets('closing while opening stops the work', (tester) async {
    late ViewerCancel seen;
    await show(
      tester,
      FakeBackend(onCheck: (cancel) {
        seen = cancel;
        return _untilCancelled(cancel);
      }),
    );

    await tester.pumpWidget(const SizedBox());
    expect(seen.isCancelled, isTrue);
  });

  testWidgets('closing releases the page on screen', (tester) async {
    final backend = await show(tester, FakeBackend());
    await tester.pumpAndSettle();

    await tester.pumpWidget(const SizedBox());
    expect(backend.rendered.every((page) => page.disposed), isTrue);
  });

  for (final (name, theme) in [
    ('light', AppTheme.light()),
    ('dark', AppTheme.dark()),
  ]) {
    testWidgets('every state meets contrast and tap targets in $name theme',
        (tester) async {
      for (final backend in [
        FakeBackend(onCheck: (_) => Completer<DocumentCheck>().future),
        FakeBackend(
          check: const DocumentCheck(
            refusal: RefusalReason.notPdf,
            notices: [],
          ),
        ),
        FakeBackend(
            onCheck: (_) => Future.error(_error(BridgeErrorKind.cancelled))),
        FakeBackend(
          onRender: (_, __) => Future.error(_error(BridgeErrorKind.timedOut)),
        ),
        FakeBackend(
          check: const DocumentCheck(notices: [DocumentNotice.webLinks]),
        ),
      ]) {
        await show(tester, backend, theme: theme);
        await tester.pump();
        await tester.pump();
        await expectLater(tester, meetsGuideline(textContrastGuideline));
        await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
        await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
        await tester.pumpWidget(const SizedBox());
      }
    });
  }

  group('opening from Papers', () {
    Future<void> showPapers(WidgetTester tester, PickResult result) async {
      final backend = FakeBackend()..image = image;
      await tester.pumpWidget(ProviderScope(
        overrides: [
          viewerBackendProvider.overrideWithValue(backend),
          documentPickerProvider.overrideWithValue(_FakePicker(result)),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const Scaffold(body: PapersScreen()),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open a PDF'));
      await tester.pumpAndSettle();
    }

    testWidgets('a picked file opens, and its copy goes when it closes',
        (tester) async {
      final copy = _FakeCopy();
      final picked = await _picked(copy);
      await showPapers(tester, picked);

      expect(find.byType(ViewerScreen), findsOneWidget);
      expect(copy.closed, 0);

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(ViewerScreen), findsNothing);
      expect(copy.closed, 1);
    });

    testWidgets('a cancelled pick does nothing', (tester) async {
      await showPapers(tester, const PickCancelled());

      expect(find.byType(ViewerScreen), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('a failed pick says why', (tester) async {
      await showPapers(tester, const PickFailed(PickFailure.tooLarge));

      expect(find.byType(ViewerScreen), findsNothing);
      expect(
          find.text(pickFailureMessage(PickFailure.tooLarge)), findsOneWidget);
    });
  });
}

/// Unlocks, or fails with [failWith].
class _FakeTools implements PdfToolsBackend {
  final asked = <(PdfTransformKind, String)>[];
  BridgeErrorKind? failWith;
  var discarded = 0;

  @override
  Future<ResultPdf> transform(
    String path,
    PdfTransform transform,
    ViewerCancel cancel,
  ) async {
    asked.add((transform.kind, transform.password));
    if (failWith case final kind?) throw _error(kind);
    return const ResultPdf(path: '/private/results/open.pdf', bytes: 9);
  }

  @override
  Future<bool> save(ResultPdf result, String name) =>
      throw UnimplementedError();

  @override
  void discard(ResultPdf result) => discarded++;
}

class _FakePicker extends DocumentPicker {
  _FakePicker(this.result);

  final PickResult result;

  @override
  Future<PickResult> pick() async => result;
}

class _FakeCopy implements PrivateCopy {
  int closed = 0;

  @override
  String get destination => '/private/picked/pw-open-1/input/document.pdf';

  @override
  int get maxBytes => 1 << 20;

  @override
  Future<int> verify() async => 10;

  @override
  void close() => closed++;
}

/// A real [PickedPdf] around [copy], made the way the picker makes one.
Future<PickedPdf> _picked(_FakeCopy copy) async {
  final picker = DocumentPicker(prepare: (_) async => copy);
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(pickerChannel, (call) async {
    return switch (call.method) {
      'pickedDir' => '/private/picked',
      _ => {'result': 'picked', 'name': 'Report.pdf'},
    };
  });
  final result = await picker.pick();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(pickerChannel, null);
  return result as PickedPdf;
}
