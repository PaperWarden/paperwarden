import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/ocr_backend.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/merge_screen.dart' show savedMessage;
import 'package:paperwarden/screens/ocr_screen.dart';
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

class _FakeBackend implements OcrBackend {
  RecognizedText answer =
      const RecognizedText(text: 'Total 12.50\nThank you\n', confidence: 88);
  BridgeErrorKind? failWith;
  Completer<void>? hold;
  final read = <String>[];
  final saved = <(String, String)>[];

  @override
  Future<RecognizedText> recognize(String path, ViewerCancel cancel) async {
    read.add(path);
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
    return answer;
  }

  @override
  Future<bool> saveText(String text, String name) async {
    saved.add((text, name));
    return true;
  }
}

void main() {
  late _FakeBackend backend;
  late List<_FakeCopy> copies;

  setUp(() {
    backend = _FakeBackend();
    copies = [];
  });

  Future<void> show(WidgetTester tester, {int images = 1}) async {
    final results = <PickResult>[];
    for (var i = 0; i < images; i++) {
      final copy = _FakeCopy('/private/picked/image-$i');
      copies.add(copy);
      results.add(await _picked(copy, 'receipt-$i.jpg'));
    }
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ocrBackendProvider.overrideWithValue(backend),
        imagePickerProvider.overrideWithValue(_QueuePicker(results)),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const OcrScreen()),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  test('text files are named after the image', () {
    expect(textFileName('receipt.jpg'), 'receipt.txt');
    expect(textFileName('scan.page.PNG'), 'scan.page.txt');
    expect(textFileName(null), 'Text.txt');
    expect(textFileName('.png'), '.png.txt');
  });

  test('the image picker offers images only', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(container.read(imagePickerProvider).types, imageTypes);
  });

  testWidgets('the picked image is read and its text can be copied and saved',
      (tester) async {
    final clipboard = <String>[];
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await show(tester);

    await tester.tap(find.text('Choose image'));
    await tester.pumpAndSettle();
    expect(backend.read, ['/private/picked/image-0']);
    expect(find.text('Total 12.50\nThank you'), findsOneWidget);
    expect(find.text(lowConfidenceNotice), findsNothing);

    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();
    expect(clipboard, ['Total 12.50\nThank you']);

    await tester.tap(find.text('Save as text'));
    await tester.pumpAndSettle();
    expect(backend.saved, [('Total 12.50\nThank you', 'receipt-0.txt')]);
    expect(find.text(savedMessage), findsOneWidget);
  });

  testWidgets('text read with low confidence is flagged', (tester) async {
    backend.answer = const RecognizedText(text: 'T0ta1 l2.5O', confidence: 41);
    await show(tester);
    await tester.tap(find.text('Choose image'));
    await tester.pumpAndSettle();
    expect(find.text(lowConfidenceNotice), findsOneWidget);
  });

  testWidgets('an image with no text says so', (tester) async {
    backend.answer = const RecognizedText(text: ' \n', confidence: 0);
    await show(tester, images: 2);
    await tester.tap(find.text('Choose image'));
    await tester.pumpAndSettle();
    expect(find.text(noTextTitle), findsOneWidget);

    await tester.tap(find.text('Choose another image'));
    await tester.pumpAndSettle();
    expect(backend.read, hasLength(2));
    expect(copies.first.closed, 1, reason: 'the first image is released');
  });

  testWidgets('a file that is not an image is refused', (tester) async {
    backend.failWith = BridgeErrorKind.refused;
    await show(tester);
    await tester.tap(find.text('Choose image'));
    await tester.pumpAndSettle();
    expect(find.text("Couldn't read this image"), findsOneWidget);
    expect(find.textContaining('PNG or JPEG'), findsOneWidget);
  });

  testWidgets('reading can be stopped, and leaving releases the image',
      (tester) async {
    backend.hold = Completer<void>();
    await show(tester);
    await tester.tap(find.text('Choose image'));
    await tester.pump();
    expect(find.text(readingTitle), findsOneWidget);

    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Choose image'), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(copies.single.closed, 1);
  });
}
