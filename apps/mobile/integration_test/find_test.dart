// Runs on an Android device or emulator: searching a PDF's text in the
// isolated service, then redacting what was found.
//
//   python scripts/fetch_qpdf.py
//   python scripts/fetch_pdfium.py android-x64   # or the device's ABI
//   flutter test integration_test/find_test.dart -d <device>

@Timeout(Duration(minutes: 3))
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:paperwarden/documents/find_backend.dart';
import 'package:paperwarden/documents/pdf_tools_backend.dart';
import 'package:paperwarden/documents/redaction_marks.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/src/rust/api/find.dart';
import 'package:paperwarden/src/rust/api/probe.dart';
import 'package:paperwarden/src/rust/api/transform.dart';
import 'package:paperwarden/src/rust/frb_generated.dart';

import 'transform_service_test.dart' show wordsPdf;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late String pdf;
  final finder = CoreFindBackend();

  setUpAll(() async {
    await RustLib.init();
    dir = await Directory.systemTemp.createTemp('find-test');
    pdf = '${dir.path}/words.pdf';
    // Page 3 is turned a quarter.
    await File(pdf).writeAsBytes(wordsPdf([
      'Nothing here',
      'Call 555-123-4567',
      'jo@example.com',
    ]));
  });

  tearDownAll(() => dir.delete(recursive: true));

  testWidgets('sensitive text is found on its page', (tester) async {
    final found = await finder.find(pdf, ViewerCancel());
    expect(found.pageCount, 3);
    expect(found.pagesWithoutText, 0);
    expect(found.finds.map((f) => (f.page, f.kind, f.text)), [
      (2, FindKind.phone, '555-123-4567'),
      (3, FindKind.email, 'jo@example.com'),
    ]);
    expect(found.finds.map((f) => boxesOf(f).length), [1, 1]);
  });

  testWidgets('words are found whatever their case', (tester) async {
    final found = await finder.find(pdf, ViewerCancel(), words: 'NOTHING HERE');
    expect(found.finds.single.page, 1);
    expect(found.finds.single.kind, FindKind.words);
  });

  testWidgets('redacting the finds leaves nothing to find', (tester) async {
    final found = await finder.find(pdf, ViewerCancel());
    final marks = RedactionMarks()
      ..addAll([
        for (final find in found.finds)
          for (final box in boxesOf(find)) (find.page, box),
      ]);
    final tools = CorePdfToolsBackend();
    final result = await tools.transform(
      pdf,
      PdfTransform(
        kind: PdfTransformKind.redact,
        quarterTurns: 0,
        firstPage: 1,
        password: '',
        ownerPassword: '',
        compressLevel: PdfCompressLevel.balanced,
        clean: noClean,
        order: Uint32List(0),
        redaction: marks.toRedaction(),
      ),
      ViewerCancel(),
    );
    final after = await finder.find(result.path, ViewerCancel());
    expect(after.finds, isEmpty);
    expect(after.pagesWithoutText, 2, reason: 'the two redacted pages');
    tools.discard(result);
  });

  testWidgets('a cancelled search stops', (tester) async {
    final cancel = ViewerCancel()..cancel();
    await expectLater(
      finder.find(pdf, cancel),
      throwsA(isA<BridgeError>()
          .having((e) => e.kind, 'kind', BridgeErrorKind.cancelled)),
    );
  });
}
