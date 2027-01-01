// Runs on a device or emulator against the real core and render service
// (#90): every corpus PDF, opened in the viewer, shows its outcome on screen,
// and closing the viewer leaves no workspace and no rendered page behind.
//
//   adb push tests/corpus /data/local/tmp/pw-corpus
//   flutter test integration_test/viewer_test.dart -d <device> \
//     --dart-define=PW_CORPUS=/data/local/tmp/pw-corpus

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:paperwarden/documents/document_copy.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/viewer_screen.dart';
import 'package:paperwarden/src/rust/frb_generated.dart';
import 'package:paperwarden/theme/app_theme.dart';

const corpusRoot = String.fromEnvironment('PW_CORPUS');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(RustLib.init);

  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('pw-viewer');
  });
  tearDown(() => root.delete(recursive: true));

  List<String> leftBehind() => [
        for (final name in ['jobs', 'pages'])
          if (Directory('${root.path}/$name').existsSync())
            ...Directory('${root.path}/$name')
                .listSync()
                .map((entry) => entry.path),
      ];

  /// Pumps until [done] or [timeout], in real time.
  Future<bool> pumpUntil(
    WidgetTester tester,
    bool Function() done, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final end = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(end)) {
      await tester.pump(const Duration(milliseconds: 100));
      if (done()) return true;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return false;
  }

  Future<void> open(WidgetTester tester, String path) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        viewerBackendProvider.overrideWithValue(
          CoreViewerBackend(root: root),
        ),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: ViewerScreen(path: path, name: path.split('/').last),
      ),
    ));
  }

  bool opening() => find.text(openingLabel).evaluate().isNotEmpty;

  testWidgets(
    'every corpus PDF shows its outcome, and closing leaves nothing',
    (tester) async {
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
        await open(tester, '$corpusRoot/$path');
        final settled = await pumpUntil(tester, () => !opening());

        bool shows(Finder finder) => finder.evaluate().isNotEmpty;
        final page = shows(find.byType(RawImage));
        // One with a password asks for it.
        final refused = shows(find.text(refusedTitle)) ||
            shows(find.text('This paper has a password'));
        final failed = shows(find.text(failedTitle));
        final repaired = shows(find.text(repairedTitle));
        final notRun = shows(find.text(notRunTitle));
        final screen = page
            ? 'page${repaired ? ' repaired' : ''}${notRun ? ' notRun' : ''}'
            : refused
                ? 'refused'
                : failed
                    ? 'failed'
                    : 'nothing';
        // ignore: avoid_print
        print(jsonEncode(
            {'fixture': path, 'outcome': outcome, 'screen': screen}));

        final ok = settled &&
            switch (outcome) {
              'accept' => page && !repaired && !notRun,
              'repair' => page && repaired,
              'neutralize' => page && notRun,
              // Refused by the check, or stopped by PaperWarden's render
              // bounds; a bound file may also open within them.
              'reject' => refused || failed,
              'bound' => refused || failed || page,
              _ => false,
            };
        if (!ok) failures.add('$path: $outcome but $screen');

        // Close the viewer, as the back button does.
        await tester.pumpWidget(const SizedBox());
        final clean = await pumpUntil(
          tester,
          () => leftBehind().isEmpty,
          timeout: const Duration(seconds: 10),
        );
        if (!clean) failures.add('$path: left ${leftBehind()}');
      }
      expect(failures, isEmpty);
    },
    skip: corpusRoot.isEmpty,
    timeout: const Timeout(Duration(minutes: 15)),
  );

  test('a stop reaches the running call after an earlier one ended', () async {
    final pdf = '${root.path}/one-page.pdf';
    File(pdf).writeAsStringSync(_pages(1));
    final cancel = ViewerCancel();
    await CoreViewerBackend(root: root).check(pdf, cancel);
    var stopped = false;
    cancel.onCancel(() => stopped = true);
    cancel.cancel();
    expect(stopped, isTrue);
  });

  testWidgets('closing while a page draws stops it and leaves nothing',
      (tester) async {
    final pdf = '${root.path}/many-pages.pdf';
    File(pdf).writeAsStringSync(_pages(40));
    await open(tester, pdf);
    expect(await pumpUntil(tester, () => !opening()), isTrue);
    expect(find.text('1 of 40'), findsWidgets);

    // Turn pages faster than they draw, then close mid-draw.
    for (var i = 0; i < 5; i++) {
      await tester.tap(find.byTooltip('Next page'));
      await tester.pump(const Duration(milliseconds: 300));
    }
    await tester.pumpWidget(const SizedBox());

    expect(
      await pumpUntil(tester, () => leftBehind().isEmpty,
          timeout: const Duration(seconds: 30)),
      isTrue,
      reason: 'left: ${leftBehind()}',
    );
  });

  testWidgets('an enlarged page is drawn again, sharper', (tester) async {
    await open(tester, '$corpusRoot/valid/pdf/one-page.pdf');
    final page = find.byType(RawImage);
    expect(await pumpUntil(tester, () => page.evaluate().isNotEmpty), isTrue);
    int pixels() => tester.widget<RawImage>(page).image!.width;
    final usual = pixels();
    final width = tester.getSize(page).width;

    final middle = tester.getCenter(find.byType(CustomScrollView));
    final one = await tester.startGesture(middle - const Offset(30, 0));
    final two = await tester.startGesture(middle + const Offset(30, 0));
    for (var i = 0; i < 15; i++) {
      await one.moveBy(const Offset(-3, 0));
      await two.moveBy(const Offset(3, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await one.up();
    await two.up();
    await tester.pump();
    expect(tester.getSize(page).width, greaterThan(width * 2));
    final watch = Stopwatch()..start();
    expect(await pumpUntil(tester, () => pixels() > usual * 1.2), isTrue);
    debugPrint('zoom: $usual to ${pixels()} pixels wide '
        'in ${watch.elapsedMilliseconds} ms');

    // Closing it leaves nothing behind.
    await tester.pumpWidget(const SizedBox());
    expect(await pumpUntil(tester, () => leftBehind().isEmpty), isTrue);
  }, skip: corpusRoot.isEmpty);
}

/// A plain PDF with [count] pages, each with a line of text.
String _pages(int count) {
  final objects = <String>[
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [${[
      for (var i = 0; i < count; i++) '${4 + 2 * i} 0 R',
    ].join(' ')}] /Count $count >>',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
  ];
  for (var i = 0; i < count; i++) {
    final stream = 'BT /F1 24 Tf 72 720 Td (Page ${i + 1}) Tj ET';
    objects
      ..add('<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] '
          '/Resources << /Font << /F1 3 0 R >> >> '
          '/Contents ${5 + 2 * i} 0 R >>')
      ..add('<< /Length ${stream.length} >>\nstream\n$stream\nendstream');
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
  out.write('trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\n'
      'startxref\n$xref\n%%EOF\n');
  return out.toString();
}
