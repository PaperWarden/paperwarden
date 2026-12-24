// Runs on an Android device or emulator: qpdf in the isolated service
// process (#80, ADR-0008).
//
//   python scripts/fetch_qpdf.py
//   python scripts/fetch_pdfium.py android-x64   # or the device's ABI
//   flutter test integration_test/transform_service_test.dart -d <device>
//
// The corpus group runs only when the corpus has been copied to the device
// and its path passed in (docs/feasibility/PW-044-isolated-qpdf.md):
//   adb push tests/corpus/... /data/local/tmp/pw-corpus/...
//   --dart-define=PW_CORPUS=/data/local/tmp/pw-corpus

// Each call starts and discards a process, and the corpus is 16 jobs.
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:paperwarden/documents/render_service.dart';
import 'package:paperwarden/src/rust/api/document.dart';
import 'package:paperwarden/src/rust/api/probe.dart';
import 'package:paperwarden/src/rust/api/render.dart';
import 'package:paperwarden/src/rust/api/transform.dart';
import 'package:paperwarden/src/rust/frb_generated.dart';

const corpusRoot = String.fromEnvironment('PW_CORPUS');

/// `ServiceStatus` codes (core/crates/service/src/lib.rs).
const transformed = 14;

/// A PDF with [pages] pages and a correct cross-reference table, with
/// [catalog] added to the catalog and [info] as its properties.
List<int> pdfWith({int pages = 1, String catalog = '', String? info}) {
  final objects = <String>[
    '<< /Type /Catalog /Pages 2 0 R $catalog>>',
    '<< /Type /Pages /Kids [${[
      for (var i = 0; i < pages; i++) '${3 + 2 * i} 0 R'
    ].join(' ')}] /Count $pages >>',
  ];
  for (var i = 0; i < pages; i++) {
    final content = '0 0 1 rg ${10 + i} 20 160 160 re f';
    objects.add(
        '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Resources << >> '
        '/Contents ${4 + 2 * i} 0 R >>');
    objects.add('<< /Length ${content.length} >>\nstream\n$content\nendstream');
  }
  if (info != null) objects.add(info);
  final out = StringBuffer('%PDF-1.7\n');
  final offsets = <int>[];
  for (final (index, body) in objects.indexed) {
    offsets.add(out.length);
    out.write('${index + 1} 0 obj\n$body\nendobj\n');
  }
  final xref = out.length;
  out.write('xref\n0 ${objects.length + 1}\n0000000000 65535 f \n');
  for (final offset in offsets) {
    out.write('${offset.toString().padLeft(10, '0')} 00000 n \n');
  }
  final infoRef = info == null ? '' : '/Info ${objects.length} 0 R ';
  out.write('trailer\n<< /Size ${objects.length + 1} /Root 1 0 R $infoRef>>\n');
  out.write('startxref\n$xref\n%%EOF\n');
  return latin1.encode(out.toString());
}

/// A PDF whose pages say [words], one each, in Helvetica. Page 3, if there
/// is one, is a landscape media box turned a quarter, so it shows upright
/// at 100 x 200 points.
List<int> wordsPdf(List<String> words) {
  final objects = <String>[
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [${[
      for (var i = 0; i < words.length; i++) '${4 + 2 * i} 0 R'
    ].join(' ')}] /Count ${words.length} >>',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
  ];
  for (final (i, word) in words.indexed) {
    final content = 'BT /F1 18 Tf 10 50 Td ($word) Tj ET';
    final shape = i == 2
        ? '/MediaBox [0 0 200 100] /Rotate 90'
        : '/MediaBox [0 0 200 200]';
    objects.add('<< /Type /Page /Parent 2 0 R $shape '
        '/Resources << /Font << /F1 3 0 R >> >> /Contents ${5 + 2 * i} 0 R >>');
    objects.add('<< /Length ${content.length} >>\nstream\n$content\nendstream');
  }
  final out = StringBuffer('%PDF-1.7\n');
  final offsets = <int>[];
  for (final (index, body) in objects.indexed) {
    offsets.add(out.length);
    out.write('${index + 1} 0 obj\n$body\nendobj\n');
  }
  final xref = out.length;
  out.write('xref\n0 ${objects.length + 1}\n0000000000 65535 f \n');
  for (final offset in offsets) {
    out.write('${offset.toString().padLeft(10, '0')} 00000 n \n');
  }
  out.write('trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\n');
  out.write('startxref\n$xref\n%%EOF\n');
  return latin1.encode(out.toString());
}

/// A one-page PDF holding a [side] x [side] RGB photo stored raw: what a
/// phone scan saved without compression looks like.
List<int> pdfWithPhoto({int side = 1200}) {
  final pixels = Uint8List(side * side * 3);
  var i = 0;
  for (var y = 0; y < side; y++) {
    for (var x = 0; x < side; x++) {
      final grain = ((x * 7919) ^ (y * 104729)) % 23;
      for (var c = 0; c < 3; c++) {
        pixels[i++] =
            (x * 200 ~/ side + y * 55 ~/ side + c * 40 + grain) & 0xFF;
      }
    }
  }
  const content = 'q 400 0 0 400 100 200 cm /Im1 Do Q';
  final out = BytesBuilder();
  final offsets = <int>[];
  void object(String body, [List<int>? data]) {
    offsets.add(out.length);
    out.add(latin1.encode('${offsets.length} 0 obj\n$body'));
    if (data != null) {
      out.add(latin1.encode('\nstream\n'));
      out.add(data);
      out.add(latin1.encode('\nendstream'));
    }
    out.add(latin1.encode('\nendobj\n'));
  }

  out.add(latin1.encode('%PDF-1.7\n'));
  object('<< /Type /Catalog /Pages 2 0 R >>');
  object('<< /Type /Pages /Kids [3 0 R] /Count 1 >>');
  object('<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] '
      '/Resources << /XObject << /Im1 4 0 R >> >> /Contents 5 0 R >>');
  object(
      '<< /Type /XObject /Subtype /Image /Width $side /Height $side '
      '/ColorSpace /DeviceRGB /BitsPerComponent 8 /Length ${pixels.length} >>',
      pixels);
  object('<< /Length ${content.length} >>', latin1.encode(content));
  final xref = out.length;
  final tail = StringBuffer('xref\n0 6\n0000000000 65535 f \n');
  for (final offset in offsets) {
    tail.write('${offset.toString().padLeft(10, '0')} 00000 n \n');
  }
  tail.write('trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n$xref\n%%EOF\n');
  out.add(latin1.encode(tail.toString()));
  return out.takeBytes();
}

/// A damaged file qpdf takes long to repair: [count] objects and no
/// cross-reference table, so qpdf scans the whole file to rebuild one, then
/// writes every object again. PaperWarden's pre-check would refuse it, so
/// it is sent straight to the service.
List<int> slowToRepair(int count) {
  final out = StringBuffer('%PDF-1.7\n');
  for (var i = 1; i <= count; i++) {
    out.write('$i 0 obj\n<< /N $i /A [$i ${i + 1} ${i + 2}] >>\nendobj\n');
  }
  out.write('trailer\n<< /Root 1 0 R >>\n%%EOF\n');
  return latin1.encode(out.toString());
}

PdfTransform transformOf(
  PdfTransformKind kind, {
  int quarterTurns = 0,
  int firstPage = 1,
  int? lastPage,
  String password = '',
  String ownerPassword = '',
  PdfCompressLevel compressLevel = PdfCompressLevel.balanced,
  PdfClean clean = const PdfClean(
      metadata: false,
      active: false,
      attachments: false,
      links: false,
      comments: false),
  List<int> order = const [],
  PdfSignature? signature,
  PdfRedaction? redaction,
}) =>
    PdfTransform(
      kind: kind,
      quarterTurns: quarterTurns,
      firstPage: firstPage,
      lastPage: lastPage,
      password: password,
      ownerPassword: ownerPassword,
      compressLevel: compressLevel,
      clean: clean,
      order: Uint32List.fromList(order),
      signature: signature,
      redaction: redaction,
    );

int count(List<int> haystack, String needle) {
  final text = latin1.decode(haystack);
  return needle.allMatches(text).length;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  late Directory root;
  late String three;
  var sequence = 0;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('pw-transform');
    three = '${root.path}/three-pages.pdf';
    await File(three).writeAsBytes(pdfWith(pages: 3));
  });
  tearDown(() => root.delete(recursive: true));

  String jobs() => '${root.path}/jobs';
  String destination() => '${root.path}/out-${sequence++}.pdf';

  void expectNoWorkspace() {
    final dir = Directory(jobs());
    final left = dir.existsSync() ? dir.listSync() : const <FileSystemEntity>[];
    expect(left, isEmpty, reason: 'workspaces left behind');
  }

  Future<TransformedPdf> run(String path, PdfTransform transform,
          {String? out,
          Future<EngineOutcome> Function(TransformRequest)? engine}) =>
      transformPdf(
        path: path,
        jobsDir: jobs(),
        destination: out ?? destination(),
        transform: transform,
        cancel: CancelHandle(),
        engine: engine ?? transformInService,
      );

  /// A request straight to the service, for inputs and limits the job
  /// runner never sends. The input is staged by hand.
  Future<ServiceAnswer> direct({
    required String input,
    int timeLimitMs = 30000,
  }) async {
    final output = File('${root.path}/direct-${sequence++}.pdf')..createSync();
    // `PWT1` + Rewrite (core/crates/qpdf/src/lib.rs, Transform::encode).
    final rewrite = [0x50, 0x57, 0x54, 0x31, 1];
    return callTransformService(
      TransformRequest(
        input: input,
        output: output.path,
        transform: Uint8List.fromList(rewrite),
        maxInputBytes: BigInt.from(256 << 20),
        maxOutputBytes: BigInt.from(256 << 20),
        timeLimitMs: BigInt.from(timeLimitMs),
        memoryBudgetBytes: BigInt.from(512 << 20),
      ),
    );
  }

  test('qpdf runs only in an isolated process without Internet', () async {
    final answer = await direct(input: three);

    expect(answer.outcome,
        const EngineOutcome(end: EngineEnd.finished, status: transformed));
    expect(answer.isolated, isTrue);
    expect(answer.internetGranted, isFalse);
    expect(answer.pid, isNot(answer.appPid));
    expect(answer.uid, isNot(answer.appUid));
    expect(answer.appPid, pid);
  });

  test('every job gets a fresh process', () async {
    final first = await direct(input: three);
    final second = await direct(input: three);
    expect(first.outcome.status, transformed);
    expect(second.outcome.status, transformed);
    expect(second.pid, isNot(first.pid));
  });

  test('rotate, extract, encrypt and decrypt run through the job runner',
      () async {
    final rotated = destination();
    await run(three, transformOf(PdfTransformKind.rotate, quarterTurns: 1),
        out: rotated);
    expect(count(File(rotated).readAsBytesSync(), '/Rotate 90'), 3);

    final extracted = destination();
    await run(
        three, transformOf(PdfTransformKind.extract, firstPage: 2, lastPage: 3),
        out: extracted);
    expect(count(File(extracted).readAsBytesSync(), '/Type /Page '), 2);

    final user = 'user-${DateTime.now().microsecondsSinceEpoch}';
    final encrypted = destination();
    await run(
        three,
        transformOf(PdfTransformKind.encrypt,
            password: user, ownerPassword: 'owner-$user'),
        out: encrypted);
    expect(count(File(encrypted).readAsBytesSync(), '/AESV3'), greaterThan(0));

    // A wrong password is a typed error; the right one restores the PDF.
    await expectLater(
      run(encrypted,
          transformOf(PdfTransformKind.decrypt, password: 'not-$user')),
      throwsA(isA<BridgeError>()
          .having((e) => e.kind, 'kind', BridgeErrorKind.engineFailed)),
    );
    final decrypted = destination();
    await run(encrypted, transformOf(PdfTransformKind.decrypt, password: user),
        out: decrypted);
    final plain = File(decrypted).readAsBytesSync();
    expect(count(plain, '/Encrypt'), 0);
    expect(count(plain, user), 0);
    expectNoWorkspace();
  });

  test('a clean copy made in the service has nothing left to find', () async {
    final hidden = '${root.path}/hidden.pdf';
    await File(hidden).writeAsBytes(pdfWith(
      pages: 2,
      catalog: '/OpenAction << /S /JavaScript /JS (/* inert */) >> ',
      info: '<< /Author (Example Author) /Producer (Test) >>',
    ));
    final before = await inspectPdf(path: hidden, cancel: CancelHandle());
    expect(before.active, [DocumentNotice.scripts]);
    expect(before.hidden, [PdfHiddenData.properties]);
    expect(before.properties.first.value, 'Example Author');

    final clean = destination();
    await run(
      hidden,
      transformOf(
        PdfTransformKind.sanitize,
        clean: const PdfClean(
          metadata: true,
          active: true,
          attachments: true,
          links: true,
          comments: true,
        ),
      ),
      out: clean,
    );
    final after = await inspectPdf(path: clean, cancel: CancelHandle());
    expect(after.refusal, isNull);
    expect(after.active, isEmpty);
    expect(after.hidden, isEmpty);
    expect(count(File(clean).readAsBytesSync(), 'Example Author'), 0);
    expectNoWorkspace();
  });

  test('arranging pages makes a new PDF of the listed pages', () async {
    final arranged = destination();
    await run(
      three,
      transformOf(PdfTransformKind.arrange, order: [3, 1, 1]),
      out: arranged,
    );
    expect(count(File(arranged).readAsBytesSync(), '/Type /Page '), 3);
    expectNoWorkspace();

    // A page past the end is refused, and leaves nothing behind.
    final past = destination();
    await expectLater(
      run(three, transformOf(PdfTransformKind.arrange, order: [4]), out: past),
      throwsA(isA<BridgeError>()),
    );
    expect(File(past).existsSync(), isFalse);
    expectNoWorkspace();
  });

  test('a signature is drawn on its page in the service', () async {
    final signed = destination();
    await run(
      three,
      transformOf(
        PdfTransformKind.sign,
        signature: PdfSignature(
          page: 2,
          x: 32768,
          y: 49152,
          width: 16384,
          height: 8192,
          ink: PdfInk.blue,
          strokeLengths: Uint16List.fromList([3, 1]),
          points: Uint16List.fromList([0, 0, 32768, 65535, 65535, 0, 1, 1]),
        ),
      ),
      out: signed,
    );
    final check = await checkPdf(path: signed, cancel: CancelHandle());
    expect(check.refusal, isNull);
    expect(count(File(signed).readAsBytesSync(), '/Type /Page '), 3);
    expectNoWorkspace();

    // A page past the end is refused, and leaves nothing behind.
    final past = destination();
    await expectLater(
      run(
        three,
        transformOf(
          PdfTransformKind.sign,
          signature: PdfSignature(
            page: 4,
            x: 0,
            y: 0,
            width: 100,
            height: 100,
            ink: PdfInk.black,
            strokeLengths: Uint16List.fromList([1]),
            points: Uint16List.fromList([0, 0]),
          ),
        ),
        out: past,
      ),
      throwsA(isA<BridgeError>()),
    );
    expect(File(past).existsSync(), isFalse);
    expectNoWorkspace();
  });

  test('redaction leaves no text to extract or search on its pages', () async {
    final input = '${root.path}/words.pdf';
    await File(input).writeAsBytes(
        wordsPdf(['Public words', 'Secret 4111', 'Turned secret']));
    final redacted = destination();
    await run(
      input,
      transformOf(
        PdfTransformKind.redact,
        // The top-left quarter of page 2, and all of page 3.
        redaction: PdfRedaction(
          pages: Uint32List.fromList([2, 3]),
          areas: Uint16List.fromList([0, 0, 32768, 32768, 0, 0, 65535, 65535]),
        ),
      ),
      out: redacted,
    );
    expectNoWorkspace();
    final bytes = File(redacted).readAsBytesSync();
    expect(count(bytes, '/DCTDecode'), 2);
    expect(count(bytes, 'Secret'), 0);

    // Each page drawn by PDFium in the service, as the viewer draws it,
    // with its text as search and screen readers get it.
    Future<(RenderedPdf, List<int>)> page(int index) async {
      final out = '${root.path}/page-${sequence++}.ppm';
      final result = await renderPdf(
        page: index,
        path: redacted,
        jobsDir: jobs(),
        destination: out,
        maxWidth: 200,
        maxHeight: 200,
        cancel: CancelHandle(),
        engine: renderInService,
      );
      return (result, File(out).readAsBytesSync());
    }

    final (first, _) = await page(0);
    expect(first.pageCount, 3);
    expect(first.text, contains('Public words'));
    final (second, secondPixels) = await page(1);
    expect(second.text.trim(), isEmpty);
    // 200 x 200: black under the box, white elsewhere.
    expect(latin1.decode(secondPixels.sublist(0, 15)), 'P6\n200 200\n255\n');
    int red(int x, int y) => secondPixels[15 + (y * 200 + x) * 3];
    expect(red(50, 50), lessThan(40));
    expect(red(150, 150), greaterThan(200));
    final (third, thirdPixels) = await page(2);
    expect(third.text.trim(), isEmpty);
    // Still upright, 100 x 200, and all black.
    expect(latin1.decode(thirdPixels.sublist(0, 15)), 'P6\n100 200\n255\n');
    expect(thirdPixels[15 + (100 * 100 + 50) * 3], lessThan(40));
    expectNoWorkspace();
  });

  test('compress shrinks a photo in the service', () async {
    final photo = '${root.path}/photo.pdf';
    File(photo).writeAsBytesSync(pdfWithPhoto());
    final compressed = destination();
    await run(photo, transformOf(PdfTransformKind.compress), out: compressed);
    final bytes = File(compressed).readAsBytesSync();
    expect(count(bytes, '/DCTDecode'), 1);
    expect(bytes.length, lessThan(File(photo).lengthSync() ~/ 10));

    // Compressing it again finds nothing worth another round of loss.
    final again = destination();
    await run(compressed, transformOf(PdfTransformKind.compress), out: again);
    expect(count(File(again).readAsBytesSync(), '/DCTDecode'), 1);
    expectNoWorkspace();
  });

  test('a merge runs in the service, every input pre-checked (#84)', () async {
    final one = '${root.path}/one-page.pdf';
    await File(one).writeAsBytes(pdfWith(pages: 1));
    final merged = destination();
    final result = await mergePdfs(
      paths: [three, one, three],
      jobsDir: jobs(),
      destination: merged,
      cancel: CancelHandle(),
      engine: mergeInService,
    );
    expect(result.bytes, BigInt.from(File(merged).lengthSync()));
    expect(count(File(merged).readAsBytesSync(), '/Type /Page '), 7);
    expectNoWorkspace();

    // A second input that is not a PDF never reaches the service.
    final notPdf = '${root.path}/not-a.pdf';
    await File(notPdf).writeAsBytes(latin1.encode('MZ an executable'));
    var reached = false;
    await expectLater(
      mergePdfs(
        paths: [three, notPdf],
        jobsDir: jobs(),
        destination: destination(),
        cancel: CancelHandle(),
        engine: (request) {
          reached = true;
          return mergeInService(request);
        },
      ),
      throwsA(isA<BridgeError>()
          .having((e) => e.kind, 'kind', BridgeErrorKind.refused)),
    );
    expect(reached, isFalse);
    expectNoWorkspace();
  });

  test('a page range outside the document is a typed error', () async {
    await expectLater(
      run(three, transformOf(PdfTransformKind.extract, firstPage: 4)),
      throwsA(isA<BridgeError>().having((e) => e.message, 'message',
          'the page range is outside the document')),
    );
    expectNoWorkspace();
  });

  test('a qpdf job past its time limit is killed with its process', () async {
    final slow = '${root.path}/slow.pdf';
    await File(slow).writeAsBytes(slowToRepair(200000));

    // How long qpdf takes with time to finish (it repairs the file).
    final started = DateTime.now();
    final finished = await direct(input: slow, timeLimitMs: 120000);
    final took = DateTime.now().difference(started);
    // ignore: avoid_print
    print('repairing 200000 objects: ${finished.outcome.end.name} '
        '${finished.outcome.status} in ${took.inMilliseconds} ms');
    expect(took, greaterThan(const Duration(seconds: 2)),
        reason: 'the input must keep qpdf busy past the watchdog');

    // With 200 ms, the watchdog kills the process at 700 ms, mid-qpdf.
    final killedAt = DateTime.now();
    final killed = await direct(input: slow, timeLimitMs: 200);
    final elapsed = DateTime.now().difference(killedAt);
    // ignore: avoid_print
    print('killed: ${killed.outcome.end.name} after '
        '${elapsed.inMilliseconds} ms');
    expect(killed.outcome.end, anyOf(EngineEnd.timedOut, EngineEnd.died));
    expect(elapsed, lessThan(took));

    // Through the job runner: Decrypt skips the input pre-check (it cannot
    // measure a protected file), so the slow file reaches qpdf, which the
    // time limit stops. The job is a typed error and leaves no workspace.
    Future<EngineOutcome> overdue(TransformRequest request) =>
        transformInService(TransformRequest(
          input: request.input,
          output: request.output,
          transform: request.transform,
          maxInputBytes: request.maxInputBytes,
          maxOutputBytes: request.maxOutputBytes,
          timeLimitMs: BigInt.from(200),
          memoryBudgetBytes: request.memoryBudgetBytes,
        ));
    final out = destination();
    await expectLater(
      run(slow, transformOf(PdfTransformKind.decrypt, password: 'x'),
          out: out, engine: overdue),
      throwsA(isA<BridgeError>().having((e) => e.kind, 'kind',
          anyOf(BridgeErrorKind.timedOut, BridgeErrorKind.engineFailed))),
    );
    expect(File(out).existsSync(), isFalse);
    expectNoWorkspace();

    // The app is alive and the next job, in a new process, runs.
    expect((await direct(input: three)).outcome.status, transformed);
  });

  group('corpus', skip: corpusRoot.isEmpty ? 'PW_CORPUS not set' : null, () {
    test('every PDF fixture meets its outcome through the service', () async {
      final manifest = jsonDecode(
        File('$corpusRoot/manifest.json').readAsStringSync(),
      ) as Map<String, Object?>;
      final fixtures = (manifest['fixtures']! as List)
          .cast<Map<String, Object?>>()
          .where((fixture) => (fixture['path']! as String).endsWith('.pdf'));
      final failures = <String>[];
      for (final fixture in fixtures) {
        final path = fixture['path']! as String;
        final outcome = fixture['outcome']! as String;
        final started = DateTime.now();
        String result;
        String? message;
        var notices = <DocumentNotice>[];
        try {
          final done = await run(
              '$corpusRoot/$path', transformOf(PdfTransformKind.rewrite));
          result = 'rewritten';
          notices = done.notices;
        } on BridgeError catch (error) {
          result = error.kind.name;
          message = error.message;
        }
        final ms = DateTime.now().difference(started).inMilliseconds;
        // ignore: avoid_print
        print(jsonEncode({
          'fixture': path,
          'outcome': outcome,
          'result': result,
          'notices': [for (final notice in notices) notice.name],
          if (message != null) 'message': message,
          'ms': ms,
        }));
        final ok = switch (outcome) {
          'accept' => result == 'rewritten' && notices.isEmpty,
          'repair' =>
            result == 'rewritten' && notices.contains(DocumentNotice.repaired),
          // qpdf keeps structure, scripts included; the pre-check flags them.
          'neutralize' => result == 'rewritten' && notices.isNotEmpty,
          // Refused by a bound, or handled within it; never a dead service.
          'bound' => result == 'rewritten' || result == 'refused',
          'reject' => result == 'refused' ||
              (result == 'engineFailed' && message != 'the PDF engine stopped'),
          _ => false,
        };
        if (!ok) failures.add('$path: $outcome but $result $message $notices');
        expectNoWorkspace();
      }
      expect(failures, isEmpty);
    });
  });
}
