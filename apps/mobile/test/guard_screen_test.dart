import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/pdf_tools_backend.dart';
import 'package:paperwarden/documents/privacy_backend.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/library/library.dart';
import 'package:paperwarden/screens/guard_screen.dart';
import 'package:paperwarden/screens/mark_words_screen.dart';
import 'package:paperwarden/screens/pdf_tool_screen.dart'
    show pdfToolsBackendProvider;
import 'package:paperwarden/screens/privacy_screen.dart';
import 'package:paperwarden/screens/viewer_screen.dart'
    show viewerBackendProvider;
import 'package:paperwarden/src/rust/api/document.dart';
import 'package:paperwarden/src/rust/api/probe.dart';
import 'package:paperwarden/src/rust/api/transform.dart';
import 'package:paperwarden/theme/app_theme.dart';
import 'package:paperwarden/widgets/password_field.dart';
import 'package:paperwarden/widgets/tool_layouts.dart';

import 'jacket_helpers.dart';
import 'library_test.dart' show FakeLibrary;
import 'privacy_screen_test.dart' show inspection;

/// Makes /r/1.pdf, /r/2.pdf and so on.
class _Tools implements PdfToolsBackend {
  final done = <(String, PdfTransform)>[];
  final saved = <String>[];
  final discarded = <String>[];

  /// The step that fails, counted from 1.
  int? failAt;

  @override
  Future<ResultPdf> transform(
    String path,
    PdfTransform transform,
    ViewerCancel cancel,
  ) async {
    done.add((path, transform));
    if (done.length == failAt) {
      throw const BridgeError(
        kind: BridgeErrorKind.engineFailed,
        message: 'test',
      );
    }
    return ResultPdf(path: '/r/${done.length}.pdf', bytes: 2048);
  }

  @override
  Future<bool> save(ResultPdf result, String name) async {
    saved.add('${result.path} as $name');
    return true;
  }

  @override
  void discard(ResultPdf result) => discarded.add(result.path);
}

class _Privacy implements PrivacyBackend {
  /// What is still in the copy; null fails.
  PdfInspection? after = inspection();
  final asked = <String>[];

  @override
  Future<PdfInspection> inspect(String path, ViewerCancel cancel) async {
    asked.add(path);
    return after ??
        (throw const BridgeError(
          kind: BridgeErrorKind.timedOut,
          message: 'test',
        ));
  }

  @override
  Future<ResultPdf> clean(String path, PdfClean clean, ViewerCancel cancel) =>
      throw UnimplementedError();

  @override
  Future<bool> save(ResultPdf result, String name) =>
      throw UnimplementedError();

  @override
  void discard(ResultPdf result) => throw UnimplementedError();
}

class _Viewer implements ViewerBackend {
  _Viewer(this.image);

  final ui.Image image;

  @override
  Future<DocumentCheck> check(String path, ViewerCancel cancel) async =>
      const DocumentCheck(notices: []);

  @override
  Future<PageImage> render(
    String path, {
    required int page,
    required int maxWidth,
    required int maxHeight,
    required ViewerCancel cancel,
  }) async =>
      PageImage(image: image.clone(), pageCount: 2, text: '');
}

void main() {
  late ui.Image image;
  late _Tools tools;
  late _Privacy privacy;
  late FakeLibrary library;

  setUpAll(() async => image = await createTestImage(width: 60, height: 80));
  setUp(() {
    tools = _Tools();
    privacy = _Privacy();
    library = FakeLibrary([]);
  });

  Future<void> show(WidgetTester tester, {bool locked = false}) async {
    tester.view.physicalSize = const Size(400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        viewerBackendProvider.overrideWithValue(_Viewer(image)),
        pdfToolsBackendProvider.overrideWithValue(tools),
        privacyBackendProvider.overrideWithValue(privacy),
        libraryBackendProvider.overrideWithValue(library),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => openGuard(
              context,
              path: '/private/lease.pdf',
              name: 'Lease.pdf',
              locked: locked,
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  /// Draws one black box on the first page.
  Future<void> mark(WidgetTester tester) async {
    final page = tester.getRect(find.byKey(redactPageKey).first);
    await tester.dragFrom(
      page.topLeft + Offset(page.width * 0.2, page.height * 0.2),
      Offset(page.width * 0.4, 10),
    );
    await tester.pump();
  }

  Future<void> password(WidgetTester tester, String one, String two) async {
    await tester.enterText(find.widgetWithText(TextField, 'Password'), one);
    await tester.enterText(
      find.widgetWithText(TextField, 'Type it again'),
      two,
    );
    await tester.pump();
  }

  testWidgets('hidden details go unless it is unticked; links stay',
      (tester) async {
    await show(tester);
    expect(isTicked(tester, 'Black out words'), isFalse);
    expect(isTicked(tester, 'Remove hidden details'), isTrue);
    expect(isTicked(tester, 'Ask for a password'), isFalse);

    await press(tester, 'Make protected copy');
    final (path, sent) = tools.done.single;
    expect(path, '/private/lease.pdf');
    expect(sent.kind, PdfTransformKind.sanitize);
    final clean = sent.clean;
    expect(
      (clean.metadata, clean.comments, clean.attachments, clean.active),
      (true, true, true, true),
    );
    expect(clean.links, isFalse);
    expect(privacy.asked, ['/r/1.pdf'], reason: 'the copy is checked');
    expect(factOf(tester, 'Blacked out'), 'Nothing');
    expect(factOf(tester, 'Hidden details'), 'Removed');
    expect(factOf(tester, 'Password'), 'Off');
    expect(factOf(tester, 'Your original'), 'Not changed');
  });

  testWidgets('nothing ticked makes nothing', (tester) async {
    await show(tester);
    await tester.tap(find.text('Remove hidden details'));
    await tester.pumpAndSettle();
    expect(canPress(tester, 'Make protected copy'), isFalse);
  });

  testWidgets('everything: in order, the password last, nothing left over',
      (tester) async {
    await show(tester);
    await tester.tap(find.text('Black out words'));
    await tester.pumpAndSettle();
    await mark(tester);
    await press(tester, 'Done, 1 place');
    expect(isTicked(tester, 'Black out words'), isTrue);
    expect(find.text('1 place chosen'), findsOneWidget);

    await revealAndTap(tester, find.text('Ask for a password'));
    await press(tester, 'Next: password');
    await password(tester, 'rent', 'tent');
    expect(find.text(passwordsDiffer), findsOneWidget);
    expect(canPress(tester, 'Make protected copy'), isFalse);
    await password(tester, 'rent', 'rent');
    await press(tester, 'Make protected copy');

    expect([
      for (final (path, sent) in tools.done) (path, sent.kind),
    ], [
      ('/private/lease.pdf', PdfTransformKind.redact),
      ('/r/1.pdf', PdfTransformKind.sanitize),
      ('/r/2.pdf', PdfTransformKind.encrypt),
    ]);
    expect(tools.done.first.$2.redaction!.pages, [1]);
    final last = tools.done.last.$2;
    expect((last.password, last.ownerPassword), ('rent', 'rent'));
    expect(privacy.asked, ['/r/2.pdf']);
    // What the steps handed on is gone; the result is not.
    expect(tools.discarded, ['/r/1.pdf', '/r/2.pdf']);
    expect(factOf(tester, 'Blacked out'), '1 place');
    expect(factOf(tester, 'Password'), 'On');

    await press(tester, 'Save to device');
    expect(tools.saved, ['/r/3.pdf as Lease (on guard).pdf']);
    expect(find.text(savedMessage), findsOneWidget);
    expect(library.calls, ['remember Lease (on guard).pdf guarded 1']);
    await press(tester, 'Done');
    expect(tools.discarded.last, '/r/3.pdf');
  });

  testWidgets('it never says more was removed than was', (tester) async {
    privacy.after = inspection(active: [DocumentNotice.scripts]);
    await show(tester);
    await press(tester, 'Make protected copy');
    expect(factOf(tester, 'Hidden details'), 'Partly removed');
    expect(
      find.textContaining(PrivacyPart.active.title, findRichText: true),
      findsOneWidget,
    );
  });

  testWidgets('a copy that could not be checked says so', (tester) async {
    privacy.after = null;
    await show(tester);
    await press(tester, 'Make protected copy');
    expect(factOf(tester, 'Hidden details'), 'Not checked');
    expect(
      find.textContaining(uncheckedMessage, findRichText: true),
      findsOneWidget,
    );
  });

  testWidgets('a step that fails leaves no unfinished copy', (tester) async {
    tools.failAt = 2;
    await show(tester);
    await tester.tap(find.text('Black out words'));
    await tester.pumpAndSettle();
    await mark(tester);
    await press(tester, 'Done, 1 place');
    await press(tester, 'Make protected copy');
    expect(find.text("Couldn't put this paper on guard"), findsOneWidget);
    expect(tools.discarded, ['/r/1.pdf']);

    // What was chosen is still there.
    await press(tester, 'Back');
    expect(isTicked(tester, 'Black out words'), isTrue);
    expect(find.text('1 place chosen'), findsOneWidget);
  });

  testWidgets('a paper that had a password is offered one again',
      (tester) async {
    await show(tester, locked: true);
    expect(isTicked(tester, 'Ask for a password'), isTrue);
    await revealAndTap(tester, find.text('Ask for a password'));
    expect(
      find.textContaining('This copy would open without it'),
      findsOneWidget,
    );
  });
}
