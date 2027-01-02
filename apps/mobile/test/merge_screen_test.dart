import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/widgets/first_page.dart';
import 'package:paperwarden/widgets/tool_layouts.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/merge_backend.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/merge_screen.dart';
import 'package:paperwarden/screens/viewer_screen.dart';
import 'package:paperwarden/src/rust/api/document.dart';
import 'package:paperwarden/src/rust/api/probe.dart';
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
  Future<int> verify() async => 2048;

  @override
  void close() => closed++;
}

/// A real [PickedPdf] around [copy], made the way the picker makes one.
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

/// Gives the queued results in order, then cancels.
class _QueuePicker extends DocumentPicker {
  _QueuePicker(this.results);

  final List<PickResult> results;

  /// How many are chosen each time.
  int most = 1;

  @override
  Future<PickResult> pick() async =>
      results.isEmpty ? const PickCancelled() : results.removeAt(0);

  /// As many as are left in the queue, up to [most].
  @override
  Future<PickedSeveral> pickSeveral(int limit) async {
    final taken = <PickResult>[];
    while (taken.length < math.min(limit, most) && results.isNotEmpty) {
      taken.add(results.removeAt(0));
    }
    return PickedSeveral(
      files: taken.whereType<PickedPdf>().toList(),
      failures: [for (final one in taken.whereType<PickFailed>()) one.reason],
    );
  }
}

class _FakeBackend implements MergeBackend {
  List<String>? merged;
  BridgeErrorKind? failWith;
  Completer<void>? hold;
  final saved = <String>[];
  final discarded = <ResultPdf>[];
  Object saveAnswer = true;

  @override
  Future<ResultPdf> merge(List<String> paths, ViewerCancel cancel) async {
    merged = paths;
    final wait = hold;
    if (wait != null) {
      cancel.onCancel(() {
        if (!wait.isCompleted) wait.complete();
      });
      await wait.future;
      if (cancel.isCancelled) {
        throw const BridgeError(
            kind: BridgeErrorKind.cancelled, message: 'cancelled');
      }
    }
    final kind = failWith;
    if (kind != null) throw BridgeError(kind: kind, message: 'test');
    return const ResultPdf(
      path: '/private/merged/merged-1.pdf',
      bytes: 3 * 1024 * 1024,
      notices: [DocumentNotice.repaired],
    );
  }

  @override
  Future<bool> save(ResultPdf merged, String name) async {
    saved.add(name);
    final answer = saveAnswer;
    if (answer is PlatformException) throw answer;
    return answer as bool;
  }

  @override
  void discard(ResultPdf merged) => discarded.add(merged);
}

/// The viewer's core is not under test here: every check fails.
class _NoViewer implements ViewerBackend {
  @override
  Future<DocumentCheck> check(String path, ViewerCancel cancel) async =>
      throw const BridgeError(kind: BridgeErrorKind.engineFailed, message: '');

  @override
  Future<PageImage> render(
    String path, {
    required int page,
    required int maxWidth,
    required int maxHeight,
    required ViewerCancel cancel,
  }) =>
      throw UnimplementedError();
}

void main() {
  late List<_FakeCopy> copies;
  late _FakeBackend backend;

  Future<void> show(
    WidgetTester tester,
    List<PickResult> results, {
    int most = 1,
  }) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        mergeBackendProvider.overrideWithValue(backend),
        viewerBackendProvider.overrideWithValue(_NoViewer()),
        documentPickerProvider
            .overrideWithValue(_QueuePicker(results)..most = most),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const MergeScreen()),
                ),
                child: const Text('Open merge'),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('Open merge'));
    await tester.pumpAndSettle();
  }

  Future<List<PickResult>> twoFiles() async => [
        await _picked(copies[0], 'January.pdf'),
        await _picked(copies[1], 'February.pdf'),
      ];

  Future<void> addFiles(WidgetTester tester, int count) async {
    for (var i = 0; i < count; i++) {
      // The first is asked for on the start screen.
      final first = jacketButton('Choose PDFs');
      await tester.tap(
        first.evaluate().isNotEmpty ? first : find.text('Add PDFs'),
      );
      await tester.pumpAndSettle();
    }
  }

  setUp(() {
    copies = [
      _FakeCopy('/private/picked/a/input/document.pdf'),
      _FakeCopy('/private/picked/b/input/document.pdf'),
    ];
    backend = _FakeBackend();
  });

  testWidgets('several PDFs are added at once', (tester) async {
    await show(tester, await twoFiles(), most: 2);
    await addFiles(tester, 1);
    expect(find.text('January'), findsOneWidget);
    expect(find.text('February'), findsOneWidget);
    expect(canPress(tester, 'Merge 2 PDFs'), isTrue);
  });

  testWidgets('merging needs two files, then runs in the order shown',
      (tester) async {
    await show(tester, await twoFiles());
    expect(jacketButton('Merge'), findsNothing);

    await addFiles(tester, 1);
    expect(find.text('January'), findsOneWidget);
    expect(canPress(tester, 'Merge'), isFalse);

    await addFiles(tester, 1);
    expect(find.text('February'), findsOneWidget);
    expect(find.textContaining('2 KB'), findsNWidgets(2));
    expect(canPress(tester, 'Merge 2 PDFs'), isTrue);

    await press(tester, 'Merge 2 PDFs');

    expect(backend.merged, [copies[0].destination, copies[1].destination]);
    expect(find.text('Your PDFs are one'), findsOneWidget);
    expect(find.textContaining('3.0 MB'), findsOneWidget);
    // What the job found is shown as the viewer shows it.
    expect(find.text('This file was damaged'), findsOneWidget);
  });

  testWidgets('the result is saved under its name and deleted on leaving',
      (tester) async {
    await show(tester, await twoFiles());
    await addFiles(tester, 2);
    await press(tester, 'Merge 2 PDFs');

    await press(tester, 'Save to device');
    expect(backend.saved, [mergedFileName]);
    expect(find.text(savedMessage), findsOneWidget);
    expect(backend.discarded, isEmpty);

    await goBack(tester);
    expect(find.byType(MergeScreen), findsNothing);
    expect(backend.discarded, hasLength(1));
    expect(copies.map((copy) => copy.closed), [1, 1]);
  });

  testWidgets('a cancelled save says nothing; a failed one says so',
      (tester) async {
    await show(tester, await twoFiles());
    await addFiles(tester, 2);
    await press(tester, 'Merge 2 PDFs');

    backend.saveAnswer = false;
    await press(tester, 'Save to device');
    expect(find.byType(SnackBar), findsNothing);

    backend.saveAnswer = PlatformException(code: 'failed');
    await press(tester, 'Save to device');
    expect(find.text(saveFailedMessage), findsOneWidget);
  });

  testWidgets('leaving with an unsaved result asks, and can save it',
      (tester) async {
    await show(tester, await twoFiles());
    await addFiles(tester, 2);
    await press(tester, 'Merge 2 PDFs');

    backend.saveAnswer = false;
    await goBack(tester, answer: 'Save first');
    expect(find.byType(MergeScreen), findsOneWidget, reason: 'not saved');
    backend.saveAnswer = true;
    await goBack(tester, answer: 'Save first');
    expect(find.byType(MergeScreen), findsNothing);
    expect(backend.saved, hasLength(2));
    expect(backend.discarded, hasLength(1));
  });

  testWidgets('a PDF can be moved without dragging', (tester) async {
    await show(tester, await twoFiles());
    await addFiles(tester, 2);
    await tester.tap(find.byTooltip('Move February'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Move up'));
    await tester.pumpAndSettle();
    await press(tester, 'Merge 2 PDFs');
    expect(backend.merged, [copies[1].destination, copies[0].destination]);
  });

  testWidgets('View opens the merged file in the viewer', (tester) async {
    await show(tester, await twoFiles());
    await addFiles(tester, 2);
    await press(tester, 'Merge 2 PDFs');

    await press(tester, 'View');
    final viewer = tester.widget<ViewerScreen>(find.byType(ViewerScreen));
    expect(viewer.path, '/private/merged/merged-1.pdf');
    expect(viewer.name, mergedFileName);
  });

  testWidgets('removing a file releases its copy', (tester) async {
    await show(tester, await twoFiles());
    await addFiles(tester, 2);

    await tester.tap(find.byTooltip('Remove January'));
    await tester.pumpAndSettle();

    expect(find.text('January'), findsNothing);
    expect(find.text('February'), findsOneWidget);
    expect(copies[0].closed, 1);
    expect(copies[1].closed, 0);
    expect(canPress(tester, 'Merge'), isFalse);
  });

  testWidgets('a refused file says what to do and keeps the list',
      (tester) async {
    backend.failWith = BridgeErrorKind.refused;
    await show(tester, await twoFiles());
    await addFiles(tester, 2);
    await press(tester, 'Merge 2 PDFs');

    expect(find.text(mergeFailedTitle), findsOneWidget);
    expect(
        find.text(mergeFailureReason(BridgeErrorKind.refused)), findsOneWidget);

    await press(tester, 'Back to the PDFs');
    expect(find.text('January'), findsOneWidget);
    expect(find.text('February'), findsOneWidget);
    expect(copies.map((copy) => copy.closed), [0, 0]);
  });

  testWidgets('cancelling a merge goes back to the files', (tester) async {
    backend.hold = Completer<void>();
    await show(tester, await twoFiles());
    await addFiles(tester, 2);
    await tester.tap(jacketButton('Merge 2 PDFs'));
    await tester.pump();

    expect(find.text(mergingTitle(2)), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(find.text('January'), findsOneWidget);
    expect(find.text(mergeFailedTitle), findsNothing);
  });

  testWidgets('a failed pick says why and adds nothing', (tester) async {
    await show(tester, [const PickFailed(PickFailure.tooLarge)]);
    await addFiles(tester, 1);

    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.byType(FileRow), findsNothing);
  });

  test('sizes read naturally', () {
    expect(formatSize(900), '900 bytes');
    expect(formatSize(2048), '2 KB');
    expect(formatSize(3 * 1024 * 1024 + 400 * 1024), '3.4 MB');
  });
}
