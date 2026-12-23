import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/security_copy.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/security_screen.dart';
import 'package:paperwarden/src/rust/api/document.dart';
import 'package:paperwarden/src/rust/api/inspect.dart';
import 'package:paperwarden/src/rust/api/probe.dart';
import 'package:paperwarden/theme/app_theme.dart';

class _FakeCopy implements PrivateCopy {
  int closed = 0;

  @override
  String get destination => '/private/picked/document.pdf';

  @override
  int get maxBytes => 1 << 20;

  @override
  Future<int> verify() async => 4096;

  @override
  void close() => closed++;
}

final _copy = _FakeCopy();

DocumentPicker _picker(String name) {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(pickerChannel, (call) async {
    if (call.method == 'pickedDir') return '/private/picked';
    expect((call.arguments as Map)['mimeTypes'], ['*/*']);
    return {'result': 'picked', 'name': name};
  });
  addTearDown(() => messenger.setMockMethodCallHandler(pickerChannel, null));
  return DocumentPicker(prepare: (_) async => _copy, types: const ['*/*']);
}

FileInspection _found(
  InspectedKind kind, [
  List<InspectedFinding> findings = const [],
  PdfInspection? pdf,
]) =>
    FileInspection(kind: kind, findings: findings, pdf: pdf);

Future<void> _check(
  WidgetTester tester,
  InspectFile inspect, {
  String name = 'letter.docx',
}) async {
  tester.view.physicalSize = const Size(1080, 3200);
  addTearDown(tester.view.reset);
  _copy.closed = 0;
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        anyFilePickerProvider.overrideWithValue(_picker(name)),
        inspectFileProvider.overrideWithValue(inspect),
      ],
      child: MaterialApp(theme: AppTheme.light(), home: const SecurityScreen()),
    ),
  );
  await tester.tap(find.text('Choose file'));
  await tester.pump();
  await tester.pump();
}

void main() {
  testWidgets('findings are shown most serious first, with their details',
      (tester) async {
    await _check(
      tester,
      (path, name, cancel) async {
        expect(path, '/private/picked/document.pdf');
        expect(name, 'letter.docx');
        return _found(InspectedKind.word, const [
          InspectedFinding(
            kind: InspectedFindingKind.webLinks,
            details: ['example.com'],
          ),
          InspectedFinding(
            kind: InspectedFindingKind.remoteContent,
            details: ['paperwarden.invalid'],
          ),
        ]);
      },
    );
    await tester.pumpAndSettle();
    expect(find.text('Be careful with this file'), findsOneWidget);
    expect(find.textContaining('Word document'), findsOneWidget);
    expect(find.text('• paperwarden.invalid'), findsOneWidget);
    expect(find.text(notAntivirus), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Loads something from elsewhere')).dy,
      lessThan(tester.getTopLeft(find.text('Has links to websites')).dy),
    );
    expect(_copy.closed, 1, reason: 'the private copy is deleted');
  });

  testWidgets('a file with no findings is not called safe', (tester) async {
    await _check(tester, (_, __, ___) async => _found(InspectedKind.text));
    await tester.pumpAndSettle();
    expect(find.text('Nothing suspicious found'), findsOneWidget);
    expect(find.text(notAntivirus), findsOneWidget);
  });

  testWidgets('a disguised name is not repeated as a disguise', (tester) async {
    await _check(
      tester,
      (_, __, ___) async => _found(InspectedKind.program),
      name: 'photo\u202Egnp.exe',
    );
    await tester.pumpAndSettle();
    expect(find.text('photo\uFFFDgnp.exe'), findsOneWidget);
  });

  testWidgets('cancelling goes back, and the copy is deleted', (tester) async {
    await _check(tester, (_, __, cancel) async {
      final stopped = Future<void>.delayed(const Duration(seconds: 1));
      var cancelled = false;
      cancel.onCancel(() => cancelled = true);
      await stopped;
      expect(cancelled, isTrue);
      throw const BridgeError(kind: BridgeErrorKind.cancelled, message: '');
    });
    await tester.tap(find.text('Cancel'));
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('Choose file'), findsOneWidget);
    expect(_copy.closed, 1);
  });

  testWidgets('a file over the limit says so', (tester) async {
    await _check(
      tester,
      (_, __, ___) async =>
          throw const BridgeError(kind: BridgeErrorKind.refused, message: ''),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('larger than PaperWarden can check'),
        findsOneWidget);
  });

  test('a PDF reports what its pre-check found, or why it was refused', () {
    PdfInspection pdf({
      RefusalReason? refusal,
      List<DocumentNotice> active = const [],
      bool damaged = false,
    }) =>
        PdfInspection(
          refusal: refusal,
          active: active,
          hidden: const [],
          properties: const [],
          earlierVersions: 0,
          damaged: damaged,
        );
    List<Concern> concerns(PdfInspection pdf) => [
          for (final item
              in securityItems(_found(InspectedKind.pdf, const [], pdf)))
            item.concern,
        ];
    expect(
      concerns(pdf(
        active: const [DocumentNotice.webLinks, DocumentNotice.scripts],
        damaged: true,
      )),
      [Concern.danger, Concern.caution, Concern.note],
    );
    expect(
      concerns(pdf(refusal: RefusalReason.expandsTooMuch)),
      [Concern.danger],
    );
    expect(
      concerns(pdf(refusal: RefusalReason.passwordRequired)),
      [Concern.caution],
    );
    expect(concerns(pdf()), isEmpty);
  });

  test('every finding and kind has words', () {
    for (final kind in InspectedFindingKind.values) {
      final items = securityItems(_found(
        InspectedKind.unknown,
        [InspectedFinding(kind: kind, details: const [])],
      ));
      expect(items.single.title, isNotEmpty);
    }
    for (final kind in InspectedKind.values) {
      expect(kindName(kind), isNotEmpty);
    }
  });
}
