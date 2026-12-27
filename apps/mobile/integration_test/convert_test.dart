// Runs on an Android device or emulator: Convert (#126) through the real
// backend, with PDFium and the image decoders in the isolated service.
//
//   flutter test integration_test/convert_test.dart -d <device>
//
// The PDF and the picture are made here, so the test needs no files on the
// device.

@Timeout(Duration(minutes: 3))
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:paperwarden/documents/convert_backend.dart';
import 'package:paperwarden/documents/result_files.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/src/rust/api/probe.dart';
import 'package:paperwarden/src/rust/frb_generated.dart';

import 'image_service_test.dart' show rgbPng;
import 'render_service_test.dart' show textPdf;

/// A PNG's width and height, from its header.
(int, int) pngSize(List<int> bytes) {
  expect(bytes.sublist(0, 8), [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  final header = ByteData.sublistView(Uint8List.fromList(bytes), 16, 24);
  return (header.getUint32(0), header.getUint32(4));
}

void expectJpeg(List<int> bytes) {
  expect(bytes.sublist(0, 2), [0xff, 0xd8]);
  expect(bytes.sublist(bytes.length - 2), [0xff, 0xd9]);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  late Directory root;
  late ConvertBackend backend;
  late String pdf;
  late String photo;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('pw-convert');
    backend = CoreConvertBackend(files: ResultFiles(root: root));
    pdf = '${root.path}/three.pdf';
    await File(pdf).writeAsBytes(textPdf(3));
    photo = '${root.path}/photo.png';
    await File(photo).writeAsBytes(rgbPng(400, 300));
  });
  tearDown(() => root.delete(recursive: true));

  void expectNoWorkspace() {
    final jobs = Directory('${root.path}/jobs');
    final left = jobs.existsSync() ? jobs.listSync() : const [];
    expect(left, isEmpty, reason: 'workspaces left behind');
  }

  test('a PDF page becomes a PNG or a JPEG no larger than asked', () async {
    final png = await backend.pagePicture(
        pdf, 2, 300, PictureFormat.png, ViewerCancel());
    expect(png.pageCount, 3);
    final bytes = File(png.picture.path).readAsBytesSync();
    expect(png.picture.bytes, bytes.length);
    final (width, height) = pngSize(bytes);
    // The 200 x 200 point page, drawn to fit 300 x 300.
    expect((width, height), (300, 300));

    final jpeg = await backend.pagePicture(
        pdf, 3, 300, PictureFormat.jpeg, ViewerCancel());
    expectJpeg(File(jpeg.picture.path).readAsBytesSync());
    // Only the pictures are left: the drawn pages are gone.
    expect(
      Directory('${root.path}/results').listSync().map((f) => f.path).toSet(),
      {png.picture.path, jpeg.picture.path},
    );
    expectNoWorkspace();
  });

  test('a PDF page is read as text', () async {
    final page = await backend.pageText(pdf, 3, ViewerCancel());
    expect(page.pageCount, 3);
    expect(page.text, contains('Page 3'));
    expectNoWorkspace();
  });

  test('a picture is converted, and shrunk when asked', () async {
    final jpeg = await backend.convertImage(
        photo, PictureFormat.jpeg, 0, ViewerCancel());
    expectJpeg(File(jpeg.path).readAsBytesSync());

    final png = await backend.convertImage(
        photo, PictureFormat.png, 200, ViewerCancel());
    final (width, height) = pngSize(File(png.path).readAsBytesSync());
    expect(width, lessThanOrEqualTo(200));
    expect((width, height), (200, 150));
    expectNoWorkspace();
  });

  test('what is not a picture is refused before the service', () async {
    await expectLater(
      backend.convertImage(pdf, PictureFormat.png, 0, ViewerCancel()),
      throwsA(isA<BridgeError>()
          .having((e) => e.kind, 'kind', BridgeErrorKind.refused)),
    );
    expectNoWorkspace();
  });
}
