import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/batch.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/pdf_tools_backend.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/batch_screen.dart';
import 'package:paperwarden/screens/viewer_screen.dart'
    show documentPickerProvider;
import 'package:paperwarden/settings/settings_backend.dart' show backupChannel;
import 'package:paperwarden/src/rust/api/probe.dart';
import 'package:paperwarden/src/rust/api/transform.dart';
import 'package:paperwarden/theme/app_theme.dart';

class _Copy implements PrivateCopy {
  _Copy(this.destination, {this.fails});
  @override
  final String destination;
  final BridgeErrorKind? fails;
  int closed = 0;
  @override
  int get maxBytes => 1 << 20;
  @override
  Future<int> verify() async {
    if (fails case final kind?) throw BridgeError(kind: kind, message: 'test');
    return 1000;
  }

  @override
  void close() => closed++;
}

class _Tools implements PdfToolsBackend {
  final ran = <(String, PdfTransformKind, String)>[];
  final discarded = <String>[];

  /// The size of each result, or an error, by step.
  final sizes = <PdfTransformKind, int>{};
  bool Function(String path, PdfTransform transform)? fails;
  void Function()? onRun;

  @override
  Future<ResultPdf> transform(
    String path,
    PdfTransform transform,
    ViewerCancel cancel,
  ) async {
    ran.add((path, transform.kind, transform.password));
    onRun?.call();
    if (cancel.isCancelled) {
      throw const BridgeError(kind: BridgeErrorKind.cancelled, message: 'test');
    }
    if (fails?.call(path, transform) ?? false) {
      throw const BridgeError(kind: BridgeErrorKind.refused, message: 'test');
    }
    return ResultPdf(
      path: '$path+${transform.kind.name}',
      bytes: sizes[transform.kind] ?? 500,
    );
  }

  @override
  Future<bool> save(ResultPdf result, String name) =>
      throw UnimplementedError();

  @override
  void discard(ResultPdf result) => discarded.add(result.path);
}

class _Saved implements SavedBatches {
  final plans = <String, BatchPlan>{};
  @override
  Future<Map<String, BatchPlan>> all() async => {...plans};
  @override
  Future<void> save(String name, BatchPlan plan) async => plans[name] = plan;
  @override
  Future<void> delete(String name) async => plans.remove(name);
}

BatchInput _input(String name) => (path: name, size: 1000, name: name);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() {
    messenger.setMockMethodCallHandler(pickerChannel, null);
    messenger.setMockMethodCallHandler(backupChannel, null);
  });

  group('the runner', () {
    test('runs the steps in order and keeps only the last file', () async {
      final tools = _Tools();
      final outcomes = await BatchRunner(tools: tools).run(
        [_input('a')],
        const BatchPlan(steps: {BatchStep.protect, BatchStep.clean}),
        'pw',
        ViewerCancel(),
      );
      expect(tools.ran, [
        ('a', PdfTransformKind.sanitize, ''),
        ('a+sanitize', PdfTransformKind.encrypt, 'pw'),
      ]);
      expect((outcomes.single as BatchDone).result.path, 'a+sanitize+encrypt');
      expect(tools.discarded, ['a+sanitize']);
    });

    test('a failure leaves no half-done file and does not stop the rest',
        () async {
      final tools = _Tools()..fails = (path, transform) => path == 'a+sanitize';
      final outcomes = await BatchRunner(tools: tools).run(
        [_input('a'), _input('b')],
        const BatchPlan(steps: {BatchStep.protect, BatchStep.clean}),
        'pw',
        ViewerCancel(),
      );
      expect(outcomes, [isA<BatchFailed>(), isA<BatchDone>()]);
      expect(tools.discarded, ['a+sanitize', 'b+sanitize']);
    });

    test('a file Compress cannot shrink is left out, or kept as it was',
        () async {
      final tools = _Tools()..sizes[PdfTransformKind.compress] = 1000;
      final runner = BatchRunner(tools: tools);
      final alone = await runner.run(
        [_input('a')],
        const BatchPlan(steps: {BatchStep.compress}),
        '',
        ViewerCancel(),
      );
      expect(alone.single, isA<BatchUnchanged>());
      final after = await runner.run(
        [_input('a')],
        const BatchPlan(steps: {BatchStep.compress, BatchStep.rotate}),
        '',
        ViewerCancel(),
      );
      expect((after.single as BatchDone).result.path, 'a+rotate');
    });

    test('stopping keeps what was finished', () async {
      final cancel = ViewerCancel();
      final tools = _Tools();
      tools.onRun = () {
        if (tools.ran.length == 2) cancel.cancel();
      };
      final outcomes = await BatchRunner(tools: tools).run(
        [_input('a'), _input('b'), _input('c')],
        const BatchPlan(steps: {BatchStep.repair}),
        '',
        cancel,
      );
      expect(outcomes.map((o) => o.input.name), ['a']);
      expect(tools.ran, hasLength(2));
    });
  });

  group('saved steps', () {
    test('come back as they were, without a password', () {
      const plan = BatchPlan(
        steps: {BatchStep.rotate, BatchStep.protect},
        quarterTurns: 3,
        level: PdfCompressLevel.smallest,
      );
      final back = BatchPlan.decode(plan.encode())!;
      expect(back.steps, plan.steps);
      expect((back.quarterTurns, back.level), (3, PdfCompressLevel.smallest));
      expect((jsonDecode(plan.encode()) as Map).keys,
          ['version', 'steps', 'quarterTurns', 'level']);
    });

    test('anything else is refused', () {
      for (final text in [
        'not json',
        '[]',
        '{}',
        '{"version":2,"steps":["clean"],"quarterTurns":1,"level":"balanced"}',
        '{"version":1,"steps":[],"quarterTurns":1,"level":"balanced"}',
        '{"version":1,"steps":["wipe"],"quarterTurns":1,"level":"balanced"}',
        '{"version":1,"steps":[4],"quarterTurns":1,"level":"balanced"}',
        '{"version":1,"steps":["clean"],"quarterTurns":9,"level":"balanced"}',
        '{"version":1,"steps":["clean"],"quarterTurns":1,"level":"x"}',
      ]) {
        expect(BatchPlan.decode(text), isNull, reason: text);
      }
    });
  });

  group('picking several', () {
    late List<_Copy> copies;
    DocumentPicker picker({BridgeErrorKind? secondFails}) {
      copies = [];
      return DocumentPicker(prepare: (_) async {
        final copy = _Copy('/picked/${copies.length}',
            fails: copies.length == 1 ? secondFails : null);
        copies.add(copy);
        return copy;
      });
    }

    void answer(Object? Function(MethodCall call) give) =>
        messenger.setMockMethodCallHandler(
          pickerChannel,
          (call) async => call.method == 'pickedDir' ? '/picked' : give(call),
        );

    test('gives a copy each and removes the unused ones', () async {
      answer((call) {
        expect(call.method, 'pickPdfs');
        expect((call.arguments as Map)['destinations'], hasLength(4));
        return {
          'result': 'picked',
          'left': 2,
          'files': [
            {'result': 'picked', 'name': 'A.pdf'},
            {'result': 'picked', 'name': 'B.pdf'},
            {'result': 'tooLarge', 'name': 'C.pdf'},
          ],
        };
      });
      final picked =
          await picker(secondFails: BridgeErrorKind.unreadable).pickSeveral(4);
      expect(picked.files.map((f) => f.name), ['A.pdf']);
      expect(picked.failures, [PickFailure.unreadable, PickFailure.tooLarge]);
      expect(picked.left, 2);
      expect(copies.map((c) => c.closed), [0, 1, 1, 1]);
    });

    test('cancelling or a broken answer leaves no copy', () async {
      for (final (reply, failures) in [
        ({'result': 'cancelled'}, 0),
        (null, 1),
        ({'result': 'picked', 'files': List.filled(9, <String, Object>{})}, 1),
      ]) {
        answer((_) => reply);
        final picked = await picker().pickSeveral(2);
        expect(picked.files, isEmpty);
        expect(picked.failures, hasLength(failures));
        expect(copies.map((c) => c.closed), [1, 1]);
      }
    });
  });

  group('the screen', () {
    late List<_Copy> copies;

    Future<void> open(
      WidgetTester tester,
      _Tools tools, {
      _Saved? saved,
      ThemeData? theme,
    }) async {
      tester.view.physicalSize = const Size(420, 1700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      copies = [];
      messenger.setMockMethodCallHandler(
        pickerChannel,
        (call) async => call.method == 'pickedDir'
            ? '/picked'
            : {
                'result': 'picked',
                'left': 0,
                'files': [
                  {'result': 'picked', 'name': 'One.pdf'},
                  {'result': 'picked', 'name': 'Two.pdf'},
                ],
              },
      );
      await tester.pumpWidget(ProviderScope(
        overrides: [
          batchRunnerProvider.overrideWithValue(BatchRunner(tools: tools)),
          savedBatchesProvider.overrideWithValue(saved ?? _Saved()),
          documentPickerProvider.overrideWithValue(
            DocumentPicker(prepare: (_) async {
              final copy = _Copy('/picked/${copies.length}');
              copies.add(copy);
              return copy;
            }),
          ),
        ],
        child: MaterialApp(
          theme: theme ?? AppTheme.light(),
          home: const BatchScreen(),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Add PDFs'));
      await tester.pumpAndSettle();
    }

    bool canStart(WidgetTester tester) =>
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, 'Start'))
            .onPressed !=
        null;

    testWidgets('runs on every PDF and saves them into a folder',
        (tester) async {
      final tools = _Tools()..fails = (path, _) => path == '/picked/1';
      await open(tester, tools);
      expect(find.text('One.pdf'), findsOneWidget);
      expect(canStart(tester), isFalse);
      await tester.tap(find.text('Remove hidden data'));
      await tester.tap(find.text('Add password'));
      await tester.pumpAndSettle();
      expect(canStart(tester), isFalse, reason: 'no password yet');
      await tester.enterText(find.widgetWithText(TextField, 'Password'), 'a1');
      await tester.enterText(
          find.widgetWithText(TextField, 'Confirm password'), 'a1');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start'));
      await tester.pumpAndSettle();
      expect(find.text('1 of 2 PDFs ready'), findsOneWidget);
      expect(find.textContaining("Can't be opened"), findsOneWidget);

      Object? sent;
      messenger.setMockMethodCallHandler(backupChannel, (call) async {
        sent = call.arguments;
        return {'result': 'saved', 'count': 1};
      });
      await tester.tap(find.text('Save to folder'));
      await tester.pumpAndSettle();
      expect(sent, {
        'files': [
          {
            'path': '/picked/0+sanitize+encrypt',
            'name': 'One (batch).pdf',
            'mimeType': 'application/pdf',
          },
        ],
      });
      expect(find.text('Saved 1 PDF'), findsOneWidget);

      // Leaving removes the copies and the results.
      await tester.pumpWidget(const SizedBox());
      expect(copies.map((c) => c.closed), everyElement(1));
      expect(tools.discarded, contains('/picked/0+sanitize+encrypt'));
    });

    testWidgets('steps are saved, used again and deleted', (tester) async {
      final saved = _Saved();
      await open(tester, _Tools(), saved: saved);
      await tester.tap(find.text('Compress'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save these steps'));
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'Name'), ' Send ');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(saved.plans['Send']!.steps, {BatchStep.compress});

      await tester.tap(find.text('Compress'));
      await tester.pumpAndSettle();
      expect(canStart(tester), isFalse);
      await tester.tap(find.text('Send'));
      await tester.pumpAndSettle();
      expect(canStart(tester), isTrue);
      await tester.tap(find.byTooltip('Delete Send'));
      await tester.pumpAndSettle();
      expect(saved.plans, isEmpty);
      expect(find.text('Send'), findsNothing);
    });

    for (final (name, theme) in [
      ('light', AppTheme.light()),
      ('dark', AppTheme.dark()),
    ]) {
      testWidgets('meets contrast and tap targets in $name', (tester) async {
        final handle = tester.ensureSemantics();
        await open(tester, _Tools(), theme: theme);
        await tester.tap(find.text('Rotate pages'));
        await tester.tap(find.text('Compress'));
        await tester.pumpAndSettle();
        await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
        await expectLater(tester, meetsGuideline(textContrastGuideline));
        handle.dispose();
      });
    }
  });
}
