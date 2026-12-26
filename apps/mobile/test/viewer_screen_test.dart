import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/document_copy.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/find_backend.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/files_screen.dart';
import 'package:paperwarden/screens/viewer_screen.dart';
import 'package:paperwarden/src/rust/api/document.dart';
import 'package:paperwarden/src/rust/api/find.dart';
import 'package:paperwarden/src/rust/api/probe.dart';
import 'package:paperwarden/theme/app_theme.dart';
import 'package:paperwarden/widgets/document_notices.dart';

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
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'Cancel'), findsOneWidget);
    expect(backend.requested, isEmpty,
        reason: 'nothing renders before the check');

    checking.complete(const DocumentCheck(notices: []));
    await tester.pumpAndSettle();
    // Page 1 first, then the next pages ahead of the reader.
    expect(backend.requested, [0, 1, 2]);
  });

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
    await tester.tap(find.byTooltip('Next match'));
    await tester.pumpAndSettle();
    expect(find.text('2 of 2'), findsOneWidget);
    expect(offset(), greaterThan(start));
    await tester.tap(find.byTooltip('Next match'));
    await tester.pumpAndSettle();
    expect(find.text('1 of 2'), findsOneWidget);
    expect(offset(), start);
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
    expect(find.text('Report.pdf'), findsOneWidget);
    expect(find.text(pageLabel(1, 3)), findsOneWidget);
  });

  final outcomes = <String, Future<PdfFindings> Function(ViewerCancel)>{
    'Not found': (_) async => _findings([], without: 1),
    'This PDF has no text to search, as in a scan': (_) async =>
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

  testWidgets('refused: the refusal shows and nothing renders', (tester) async {
    final backend = await show(
      tester,
      FakeBackend(
        check: const DocumentCheck(
          refusal: RefusalReason.passwordRequired,
          notices: [],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(DocumentRefusal), findsOneWidget);
    expect(find.text(refusedTitle), findsOneWidget);
    expect(find.text(refusalReason(RefusalReason.passwordRequired)),
        findsOneWidget);
    expect(backend.requested, isEmpty);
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

    expect(find.text('Report.pdf'), findsOneWidget);
    expect(find.text(pageLabel(1, 3)), findsOneWidget);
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

    expect(find.text(pageLabel(3, 3)), findsOneWidget);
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

    expect(find.text(pageLabel(9, 12)), findsOneWidget);
    expect(first.disposed, isTrue);
    final held = backend.rendered.where((page) => !page.disposed);
    expect(held.length, lessThanOrEqualTo(kept));

    // Going back one page shows it at once: it was kept, not drawn again.
    final drawn = backend.requested.length;
    await tester.tap(find.byTooltip('Previous page'));
    await tester.pumpAndSettle();
    expect(find.text(pageLabel(8, 12)), findsOneWidget);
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
            .widget<Text>(find.textContaining(RegExp(r'^Page \d+ of 12$')))
            .data!;
        final shown = int.parse(counter.split(' ')[1]);
        expect(shown, anyOf(page, 12));
        if (shown == 12) break;
      }
      expect(find.text(pageLabel(12, 12)), findsWidgets);
      expect(button('Next page').onPressed, isNull);

      // Going back from the end moves the list and the counter.
      await tester.tap(find.byTooltip('Previous page'));
      await tester.pumpAndSettle();
      expect(button('Next page').onPressed, isNotNull);
      expect(find.text(pageLabel(12, 12)), findsNothing);
    });
  }

  testWidgets('pages are one continuous scroll', (tester) async {
    final backend = await show(tester, FakeBackend(pageCount: 4));
    await tester.pumpAndSettle();

    await tester.drag(find.byType(CustomScrollView), const Offset(0, -1500));
    await tester.pumpAndSettle();

    expect(find.text(pageLabel(2, 4)), findsOneWidget);
    expect(backend.requested.toSet(), {0, 1, 2, 3});
  });

  testWidgets('cancelled: stopping while opening', (tester) async {
    await show(tester, FakeBackend(onCheck: _untilCancelled));

    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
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
    await tester.ensureVisible(find.widgetWithText(TextButton, 'Cancel'));
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(find.text(pageCancelled), findsOneWidget);
    expect(backend.cancels[1]!.isCancelled, isTrue);

    hold = false;
    await tester
        .ensureVisible(find.widgetWithText(OutlinedButton, 'Show page'));
    await tester.tap(find.widgetWithText(OutlinedButton, 'Show page'));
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
    await tester
        .ensureVisible(find.widgetWithText(OutlinedButton, 'Try again'));
    await tester.tap(find.widgetWithText(OutlinedButton, 'Try again'));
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

  group('opening from Files', () {
    Future<void> showFiles(WidgetTester tester, PickResult result) async {
      final backend = FakeBackend()..image = image;
      await tester.pumpWidget(ProviderScope(
        overrides: [
          viewerBackendProvider.overrideWithValue(backend),
          documentPickerProvider.overrideWithValue(_FakePicker(result)),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const Scaffold(body: FilesScreen()),
        ),
      ));
      await tester.tap(find.text('Open a PDF'));
      await tester.pumpAndSettle();
    }

    testWidgets('a picked file opens, and its copy goes when it closes',
        (tester) async {
      final copy = _FakeCopy();
      final picked = await _picked(copy);
      await showFiles(tester, picked);

      expect(find.byType(ViewerScreen), findsOneWidget);
      expect(copy.closed, 0);

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(ViewerScreen), findsNothing);
      expect(copy.closed, 1);
    });

    testWidgets('a cancelled pick does nothing', (tester) async {
      await showFiles(tester, const PickCancelled());

      expect(find.byType(ViewerScreen), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('a failed pick says why', (tester) async {
      await showFiles(tester, const PickFailed(PickFailure.tooLarge));

      expect(find.byType(ViewerScreen), findsNothing);
      expect(
          find.text(pickFailureMessage(PickFailure.tooLarge)), findsOneWidget);
    });
  });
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
