import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/convert_backend.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/history/history.dart';
import 'package:paperwarden/screens/convert_screen.dart';
import 'package:paperwarden/screens/images_to_pdf_screen.dart';
import 'package:paperwarden/screens/merge_screen.dart' show savedMessage;
import 'package:paperwarden/screens/ocr_screen.dart' show imagePickerProvider;
import 'package:paperwarden/screens/viewer_screen.dart'
    show documentPickerProvider;
import 'package:paperwarden/src/rust/api/probe.dart';
import 'package:paperwarden/theme/app_theme.dart';

import 'history_settings_test.dart' show FakeHistory;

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

class _FakeBackend implements ConvertBackend {
  _FakeBackend({this.pages = 3, this.texts});

  final int pages;
  final List<String>? texts;
  BridgeErrorKind? failWith;
  int? failOnPage;

  final drawn = <(int page, int side, PictureFormat format)>[];
  final converted = <(PictureFormat format, int side)>[];
  final saved = <(String name, String mime)>[];
  final savedAll = <(List<String> names, String mime)>[];
  final discarded = <ResultPdf>[];
  String? textWritten;
  int? saveAllAnswer = -1;
  var sequence = 0;

  ResultPdf _next(int bytes) =>
      ResultPdf(path: '/r/${sequence++}', bytes: bytes);

  void _maybeFail(int page) {
    final kind = failWith;
    if (kind != null && (failOnPage == null || failOnPage == page)) {
      throw BridgeError(kind: kind, message: 'failed');
    }
  }

  @override
  Future<PageText> pageText(String path, int page, ViewerCancel cancel) async {
    _maybeFail(page);
    final all = texts ?? [for (var i = 1; i <= pages; i++) 'Page $i words'];
    return (pageCount: all.length, text: all[page - 1]);
  }

  @override
  Future<({int pageCount, ResultPdf picture})> pagePicture(
    String path,
    int page,
    int longSide,
    PictureFormat format,
    ViewerCancel cancel,
  ) async {
    _maybeFail(page);
    drawn.add((page, longSide, format));
    return (pageCount: pages, picture: _next(1000));
  }

  @override
  Future<ResultPdf> convertImage(
    String path,
    PictureFormat format,
    int maxSide,
    ViewerCancel cancel,
  ) async {
    _maybeFail(1);
    converted.add((format, maxSide));
    return _next(2048);
  }

  @override
  Future<ResultPdf> textFile(String text) async {
    textWritten = text;
    return _next(text.length);
  }

  @override
  Future<bool> save(ResultPdf file, String name, String mimeType) async {
    saved.add((name, mimeType));
    return true;
  }

  @override
  Future<int?> saveAll(
    List<({ResultPdf file, String name})> files,
    String mimeType,
  ) async {
    savedAll.add(([for (final f in files) f.name], mimeType));
    final answer = saveAllAnswer;
    if (answer == null) return null;
    if (answer >= 0 && answer < files.length) throw SaveAllFailed(answer);
    return files.length;
  }

  @override
  void discard(ResultPdf file) => discarded.add(file);
}

void main() {
  late _FakeCopy copy;

  setUp(() => copy = _FakeCopy('/private/picked/x'));

  Future<void> show(
    WidgetTester tester,
    _FakeBackend backend, {
    String name = 'Lease.pdf',
    FakeHistory? history,
  }) async {
    tester.view.physicalSize = const Size(800, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final picked = await _picked(copy, name);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        convertBackendProvider.overrideWithValue(backend),
        if (history != null)
          historyRepositoryProvider.overrideWithValue(history),
        documentPickerProvider.overrideWithValue(_QueuePicker([picked])),
        imagePickerProvider.overrideWithValue(_QueuePicker([picked])),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const ConvertScreen()),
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

  test('names and text are put together as the user expects', () {
    expect(fileStem('Lease.pdf'), 'Lease');
    expect(fileStem('photo.final.JPG'), 'photo.final');
    expect(fileStem('.pdf'), '.pdf');
    expect(fileStem(null), 'Document');
    expect(pagePictureName('Lease', 7, 12, PictureFormat.png),
        'Lease - page 07.png');
    expect(pagePictureName('Lease', 7, 120, PictureFormat.jpeg),
        'Lease - page 007.jpg');
    expect(pagePictureName('Lease', 1, 1, PictureFormat.png),
        'Lease - page 01.png');
    expect(joinPages(['One  \n', '', 'Three']), 'One\n\n\n\nThree');
    expect(joinPages(['', ' ']), isEmpty);
  });

  testWidgets('offers what it can convert, and says what it cannot',
      (tester) async {
    await show(tester, _FakeBackend());
    for (final kind in ConvertKind.values) {
      expect(find.text(kind.title), findsOneWidget);
    }
    expect(find.text('Pictures to PDF'), findsOneWidget);
    expect(find.text(officeMessage), findsOneWidget);
    await tester.tap(find.text('Pictures to PDF'));
    await tester.pumpAndSettle();
    expect(find.byType(ImagesToPdfScreen), findsOneWidget);
  });

  testWidgets('every page becomes a picture, saved in a folder',
      (tester) async {
    final backend = _FakeBackend(pages: 3);
    await show(tester, backend);
    await tester.tap(find.text('PDF to pictures'));
    await tester.pumpAndSettle();
    expect(find.text('Lease.pdf'), findsOneWidget);
    await tester.tap(find.text('JPEG'));
    await tester.tap(find.text('Large'));
    await tester.pump();
    expect(find.text(PageSize.large.description), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Convert'));
    await tester.pumpAndSettle();

    expect(backend.drawn, [
      for (var page = 1; page <= 3; page++)
        (page, PageSize.large.pixels, PictureFormat.jpeg),
    ]);
    expect(find.text('Your 3 pictures are ready'), findsOneWidget);
    await tester.tap(find.text('Save to a folder'));
    await tester.pumpAndSettle();
    expect(backend.savedAll.single.$1, [
      'Lease - page 01.jpg',
      'Lease - page 02.jpg',
      'Lease - page 03.jpg',
    ]);
    expect(backend.savedAll.single.$2, 'image/jpeg');
    expect(find.text('Saved 3 pictures'), findsOneWidget);

    // Back deletes them; so does leaving.
    await tester.tap(find.widgetWithText(TextButton, 'Back'));
    await tester.pumpAndSettle();
    expect(backend.discarded, hasLength(3));
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(copy.closed, 1);
  });

  testWidgets('pictures saved in a folder are in the job history',
      (tester) async {
    for (final (pages, name) in [
      (3, '3 pictures'),
      (1, 'Lease - page 01.png'),
    ]) {
      final history = FakeHistory();
      await show(tester, _FakeBackend(pages: pages), history: history);
      await tester.tap(find.text('PDF to pictures'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Convert'));
      await tester.pumpAndSettle();
      expect(history.saved, isEmpty);
      await tester.tap(find.text('Save to a folder'));
      await tester.pumpAndSettle();
      expect(history.saved.single.operation, 'Convert');
      expect(history.saved.single.name, name);
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('saving that stops part way says how far it got', (tester) async {
    final backend = _FakeBackend(pages: 3)..saveAllAnswer = 1;
    await show(tester, backend);
    await tester.tap(find.text('PDF to pictures'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Convert'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save to a folder'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Saving stopped after 1 of 3'), findsOneWidget);
  });

  testWidgets('a page that fails deletes the pages made', (tester) async {
    final backend = _FakeBackend(pages: 3)
      ..failWith = BridgeErrorKind.engineFailed
      ..failOnPage = 3;
    await show(tester, backend);
    await tester.tap(find.text('PDF to pictures'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Convert'));
    await tester.pumpAndSettle();
    expect(find.text("Couldn't convert this PDF"), findsOneWidget);
    expect(backend.discarded, hasLength(2));
  });

  testWidgets('a PDF past the page limit is refused', (tester) async {
    final backend = _FakeBackend(pages: maxConvertPages + 1);
    await show(tester, backend);
    await tester.tap(find.text('PDF to pictures'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Convert'));
    await tester.pumpAndSettle();
    expect(find.text(tooManyPagesMessage(maxConvertPages + 1)), findsOneWidget);
    expect(backend.drawn, hasLength(1));
    expect(backend.discarded, hasLength(1));
  });

  testWidgets('the text of every page is shown, copied and saved',
      (tester) async {
    final backend = _FakeBackend(texts: ['First page', '', 'Third page']);
    await show(tester, backend);
    await tester.tap(find.text('PDF to text'));
    await tester.pumpAndSettle();
    expect(backend.textWritten, 'First page\n\n\n\nThird page');
    expect(find.text('The text is ready'), findsOneWidget);
    expect(find.textContaining('3 pages'), findsOneWidget);
    expect(find.text('First page\n\n\n\nThird page'), findsOneWidget);

    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      },
    );
    await tester.tap(find.text('Copy all'));
    await tester.pumpAndSettle();
    expect(copied, 'First page\n\n\n\nThird page');

    await tester.tap(find.text('Save as text'));
    await tester.pumpAndSettle();
    expect(backend.saved, [('Lease.txt', 'text/plain')]);
    expect(find.text(savedMessage), findsOneWidget);
  });

  testWidgets('a PDF without text points to Recognize text', (tester) async {
    final backend = _FakeBackend(texts: ['', '  ']);
    await show(tester, backend);
    await tester.tap(find.text('PDF to text'));
    await tester.pumpAndSettle();
    expect(find.text('No text found'), findsOneWidget);
    expect(find.text(noTextMessage), findsOneWidget);
    expect(find.text('Save as text'), findsNothing);
    expect(backend.textWritten, isNull);
  });

  testWidgets('a picture is converted and saved under its own name',
      (tester) async {
    final backend = _FakeBackend();
    await show(tester, backend, name: 'Holiday.JPG');
    await tester.tap(find.text('Picture to PNG or JPEG'));
    await tester.pumpAndSettle();
    expect(find.text(pictureNote), findsOneWidget);
    await tester.tap(find.text('1024 px'));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Convert'));
    await tester.pumpAndSettle();
    expect(backend.converted, [(PictureFormat.png, 1024)]);
    expect(find.text('Your PNG is ready'), findsOneWidget);
    await tester.tap(find.text('Save to device'));
    await tester.pumpAndSettle();
    expect(backend.saved, [('Holiday.png', 'image/png')]);
  });

  testWidgets('a picture that cannot be read says so', (tester) async {
    final backend = _FakeBackend()..failWith = BridgeErrorKind.refused;
    await show(tester, backend, name: 'x.png');
    await tester.tap(find.text('Picture to PNG or JPEG'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Convert'));
    await tester.pumpAndSettle();
    expect(find.text("Couldn't convert this picture"), findsOneWidget);
    expect(find.text(convertFailureReason(BridgeErrorKind.refused)),
        findsOneWidget);
    await tester.tap(find.widgetWithText(OutlinedButton, 'Back'));
    await tester.pumpAndSettle();
    expect(find.text('PDF to text'), findsOneWidget);
  });
}
