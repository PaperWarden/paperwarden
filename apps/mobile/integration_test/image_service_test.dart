// Runs on an Android device or emulator: Scan (#117) and Images to PDF
// (#121) in the isolated service process.
//
//   flutter test integration_test/image_service_test.dart -d <device>
//
// The photo is a PNG made here, so the test needs no files on the device.

@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:paperwarden/documents/render_service.dart';
import 'package:paperwarden/src/rust/api/probe.dart';
import 'package:paperwarden/src/rust/api/scan.dart';
import 'package:paperwarden/src/rust/frb_generated.dart';

/// CRC-32 as PNG chunks use it.
int _crc(List<int> bytes) {
  var crc = 0xffffffff;
  for (final byte in bytes) {
    crc ^= byte;
    for (var k = 0; k < 8; k++) {
      crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xedb88320 : crc >> 1;
    }
  }
  return crc ^ 0xffffffff;
}

/// An RGB PNG, [width] x [height], of a colour gradient.
List<int> rgbPng(int width, int height) {
  final raw = BytesBuilder();
  for (var y = 0; y < height; y++) {
    raw.addByte(0); // No filter.
    for (var x = 0; x < width; x++) {
      raw.add([x * 255 ~/ width, y * 255 ~/ height, 160]);
    }
  }
  List<int> chunk(String type, List<int> data) {
    final body = [...latin1.encode(type), ...data];
    final length = ByteData(4)..setUint32(0, data.length);
    final crc = ByteData(4)..setUint32(0, _crc(body));
    return [
      ...length.buffer.asUint8List(),
      ...body,
      ...crc.buffer.asUint8List(),
    ];
  }

  final header = ByteData(13)
    ..setUint32(0, width)
    ..setUint32(4, height)
    ..setUint8(8, 8) // Bit depth.
    ..setUint8(9, 2); // RGB.
  return [
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, //
    ...chunk('IHDR', header.buffer.asUint8List()),
    ...chunk('IDAT', zlib.encode(raw.takeBytes())),
    ...chunk('IEND', const []),
  ];
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  late Directory root;
  late String photo;
  var sequence = 0;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('pw-image');
    photo = '${root.path}/photo.png';
    await File(photo).writeAsBytes(rgbPng(400, 300));
  });
  tearDown(() => root.delete(recursive: true));

  String jobs() => '${root.path}/jobs';
  String destination() => '${root.path}/out-${sequence++}.pdf';

  Future<String> make(String input, ScanMode mode) async {
    final out = destination();
    final cancel = CancelHandle();
    try {
      await scanPhoto(
        path: input,
        jobsDir: jobs(),
        destination: out,
        mode: mode,
        cancel: cancel,
        engine: scanInService,
      );
    } finally {
      cancel.dispose();
    }
    return latin1.decode(File(out).readAsBytesSync());
  }

  test('images to PDF keeps the picture, on each page size', () async {
    for (final (mode, mediaBox) in [
      (ScanMode.fitImage, '/MediaBox [0 0 841.89 631.42]'),
      // A landscape picture turns the sheet.
      (ScanMode.a4, '/MediaBox [0 0 841.89 595.28]'),
      (ScanMode.letter, '/MediaBox [0 0 792.00 612.00]'),
    ]) {
      final pdf = await make(photo, mode);
      expect(pdf, startsWith('%PDF-'), reason: '$mode');
      expect(pdf, contains('/Width 400 /Height 300'), reason: '$mode');
      expect(pdf, contains('/DeviceRGB'), reason: '$mode');
      expect(pdf, contains(mediaBox), reason: '$mode');
    }
    final left = Directory(jobs()).listSync();
    expect(left, isEmpty, reason: 'workspaces left behind');
  });

  test('scan still corrects, to a grey page', () async {
    final pdf = await make(photo, ScanMode.correct);
    expect(pdf, contains('/DeviceGray'));
    expect(pdf, isNot(contains('/DeviceRGB')));
  });

  test('what is not an image is refused', () async {
    final text = '${root.path}/note.png';
    await File(text).writeAsString('not an image');
    await expectLater(
      make(text, ScanMode.a4),
      throwsA(isA<BridgeError>()
          .having((e) => e.kind, 'kind', BridgeErrorKind.refused)),
    );
  });
}
