// Runs on an Android device or emulator: the security check through the real
// bridge, on files written here.
//
//   flutter test integration_test/security_test.dart -d <device>

@Timeout(Duration(minutes: 3))
library;

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/security_screen.dart';
import 'package:paperwarden/src/rust/api/inspect.dart';
import 'package:paperwarden/src/rust/api/probe.dart';
import 'package:paperwarden/src/rust/frb_generated.dart';

import 'transform_service_test.dart' show wordsPdf;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  final container = ProviderContainer();
  final inspect = container.read(inspectFileProvider);

  setUpAll(() async {
    await RustLib.init();
    dir = await Directory.systemTemp.createTemp('security-test');
  });

  tearDownAll(() async {
    container.dispose();
    await dir.delete(recursive: true);
  });

  Future<FileInspection> check(List<int> bytes, String name) async {
    final file = File('${dir.path}/document.pdf');
    await file.writeAsBytes(bytes);
    return inspect(file.path, name, ViewerCancel());
  }

  testWidgets('a program is found behind a document name', (tester) async {
    final found = await check('MZ and more'.codeUnits, 'invoice.pdf');
    expect(found.kind, InspectedKind.program);
    expect(found.findings.map((finding) => finding.kind), [
      InspectedFindingKind.program,
      InspectedFindingKind.wrongExtension,
    ]);
  });

  testWidgets('a web page shows where it loads from', (tester) async {
    final found = await check(
      '<html><img src="https://paperwarden.invalid/a.png"></html>'.codeUnits,
      'page.html',
    );
    expect(found.kind, InspectedKind.webPage);
    expect(found.findings.single.details, ['paperwarden.invalid']);
  });

  testWidgets('a plain PDF has a report without findings', (tester) async {
    final found = await check(wordsPdf(['Hello']), 'a.pdf');
    expect(found.kind, InspectedKind.pdf);
    expect(found.findings, isEmpty);
    expect(found.pdf!.refusal, isNull);
    expect(found.pdf!.active, isEmpty);
  });

  testWidgets('a cancelled check stops', (tester) async {
    final file = File('${dir.path}/document.pdf');
    await file.writeAsBytes([1, 2, 3]);
    await expectLater(
      inspect(file.path, null, ViewerCancel()..cancel()),
      throwsA(isA<BridgeError>().having(
        (error) => error.kind,
        'kind',
        BridgeErrorKind.cancelled,
      )),
    );
  });
}
