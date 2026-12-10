import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/merge_backend.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/merge_screen.dart';
import 'package:paperwarden/screens/viewer_screen.dart';
import 'package:paperwarden/src/rust/api/document.dart';
import 'package:paperwarden/src/rust/api/probe.dart';
import 'package:paperwarden/theme/app_theme.dart';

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

  @override
  Future<PickResult> pick() async =>
      results.isEmpty ? const PickCancelled() : results.removeAt(0);
}

class _FakeBackend implements MergeBackend {
  List<String>? merged;
  BridgeErrorKind? failWith;
  Completer<void>? hold;
  final saved = <String>[];
  final discarded = <MergedPdf>[];
  Object saveAnswer = true;

  @override
  Future<MergedPdf> merge(List<String> paths, ViewerCancel cancel) async {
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
    return const MergedPdf(
      path: '/private/merged/merged-1.pdf',
      bytes: 3 * 1024 * 1024,
      notices: [DocumentNotice.repaired],
    );
  }

  @override
  Future<bool> save(MergedPdf merged, String name) async {
    saved.add(name);
    final answer = saveAnswer;
    if (answer is PlatformException) throw answer;
    return answer as bool;
  }

  @override
  void discard(MergedPdf merged) => discarded.add(merged);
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

  Future<void> show(WidgetTester tester, List<PickResult> results) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        mergeBackendProvider.overrideWithValue(backend),
        viewerBackendProvider.overrideWithValue(_NoViewer()),
        documentPickerProvider.overrideWithValue(_QueuePicker(results)),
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
      await tester.tap(find.text('Add PDF'));
      await tester.pumpAndSettle();
    }
  }

  FilledButton mergeButton(WidgetTester tester) => tester.widget<FilledButton>(
        find.ancestor(
          of: find.text('Merge'),
          matching: find.byWidgetPredicate((w) => w is FilledButton),
        ),
      );

  setUp(() {
    copies = [
      _FakeCopy('/private/picked/a/input/document.pdf'),
      _FakeCopy('/private/picked/b/input/document.pdf'),
    ];
    backend = _FakeBackend();
  });

  testWidgets('merging needs two files, then runs in the order shown',
      (tester) async {
    await show(tester, await twoFiles());
    expect(mergeButton(tester).onPressed, isNull);

    await addFiles(tester, 1);
    expect(find.text('January.pdf'), findsOneWidget);
    expect(mergeButton(tester).onPressed, isNull);

    await addFiles(tester, 1);
    expect(find.text('February.pdf'), findsOneWidget);
    expect(find.text('2 KB'), findsNWidgets(2));
    expect(mergeButton(tester).onPressed, isNotNull);

    await tester.tap(find.text('Merge'));
    await tester.pumpAndSettle();

    expect(backend.merged, [copies[0].destination, copies[1].destination]);
    expect(find.text('Merged 2 PDFs'), findsOneWidget);
    expect(find.textContaining('3.0 MB'), findsOneWidget);
    // What the job found is shown as the viewer shows it.
    expect(find.text('This file was damaged'), findsOneWidget);
  });

  testWidgets('the result is saved under its name and deleted on leaving',
      (tester) async {
    await show(tester, await twoFiles());
    await addFiles(tester, 2);
    await tester.tap(find.text('Merge'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('Save to device'));
    await tester.tap(find.text('Save to device'));
    await tester.pumpAndSettle();
    expect(backend.saved, [mergedFileName]);
    expect(find.text(savedMessage), findsOneWidget);
    expect(backend.discarded, isEmpty);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byType(MergeScreen), findsNothing);
    expect(backend.discarded, hasLength(1));
    expect(copies.map((copy) => copy.closed), [1, 1]);
  });

  testWidgets('a cancelled save says nothing; a failed one says so',
      (tester) async {
    await show(tester, await twoFiles());
    await addFiles(tester, 2);
    await tester.tap(find.text('Merge'));
    await tester.pumpAndSettle();

    backend.saveAnswer = false;
    await tester.ensureVisible(find.text('Save to device'));
    await tester.tap(find.text('Save to device'));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);

    backend.saveAnswer = PlatformException(code: 'failed');
    await tester.ensureVisible(find.text('Save to device'));
    await tester.tap(find.text('Save to device'));
    await tester.pumpAndSettle();
    expect(find.text(saveFailedMessage), findsOneWidget);
  });

  testWidgets('View opens the merged file in the viewer', (tester) async {
    await show(tester, await twoFiles());
    await addFiles(tester, 2);
    await tester.tap(find.text('Merge'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('View'));
    await tester.tap(find.text('View'));
    await tester.pumpAndSettle();
    final viewer = tester.widget<ViewerScreen>(find.byType(ViewerScreen));
    expect(viewer.path, '/private/merged/merged-1.pdf');
    expect(viewer.name, mergedFileName);
  });

  testWidgets('removing a file releases its copy', (tester) async {
    await show(tester, await twoFiles());
    await addFiles(tester, 2);

    await tester.tap(find.byTooltip('Remove').first);
    await tester.pumpAndSettle();

    expect(find.text('January.pdf'), findsNothing);
    expect(find.text('February.pdf'), findsOneWidget);
    expect(copies[0].closed, 1);
    expect(copies[1].closed, 0);
    expect(mergeButton(tester).onPressed, isNull);
  });

  testWidgets('a refused file says what to do and keeps the list',
      (tester) async {
    backend.failWith = BridgeErrorKind.refused;
    await show(tester, await twoFiles());
    await addFiles(tester, 2);
    await tester.tap(find.text('Merge'));
    await tester.pumpAndSettle();

    expect(find.text(mergeFailedTitle), findsOneWidget);
    expect(
        find.text(mergeFailureReason(BridgeErrorKind.refused)), findsOneWidget);

    await tester.tap(find.text('Back to files'));
    await tester.pumpAndSettle();
    expect(find.text('January.pdf'), findsOneWidget);
    expect(find.text('February.pdf'), findsOneWidget);
    expect(copies.map((copy) => copy.closed), [0, 0]);
  });

  testWidgets('cancelling a merge goes back to the files', (tester) async {
    backend.hold = Completer<void>();
    await show(tester, await twoFiles());
    await addFiles(tester, 2);
    await tester.tap(find.text('Merge'));
    await tester.pump();

    expect(find.text(mergingTitle(2)), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(find.text('January.pdf'), findsOneWidget);
    expect(find.text(mergeFailedTitle), findsNothing);
  });

  testWidgets('a failed pick says why and adds nothing', (tester) async {
    await show(tester, [const PickFailed(PickFailure.tooLarge)]);
    await addFiles(tester, 1);

    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.byType(Card), findsNothing);
  });

  test('sizes read naturally', () {
    expect(formatSize(900), '900 bytes');
    expect(formatSize(2048), '2 KB');
    expect(formatSize(3 * 1024 * 1024 + 400 * 1024), '3.4 MB');
  });
}
