import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/privacy_backend.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/merge_screen.dart' show savedMessage;
import 'package:paperwarden/screens/privacy_screen.dart';
import 'package:paperwarden/screens/viewer_screen.dart'
    show documentPickerProvider;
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

PdfInspection inspection({
  List<DocumentNotice> active = const [],
  List<PdfHiddenData> hidden = const [],
  List<PdfProperty> properties = const [],
  int earlierVersions = 0,
  RefusalReason? refusal,
}) =>
    PdfInspection(
      refusal: refusal,
      active: active,
      hidden: hidden,
      properties: properties,
      earlierVersions: earlierVersions,
      damaged: false,
    );

/// Everything the hidden-data corpus fixture carries.
final _everything = inspection(
  active: const [
    DocumentNotice.scripts,
    DocumentNotice.webLinks,
    DocumentNotice.embeddedFiles,
  ],
  hidden: const [
    PdfHiddenData.properties,
    PdfHiddenData.xmpMetadata,
    PdfHiddenData.comments,
    PdfHiddenData.thumbnails,
    PdfHiddenData.applicationData,
    PdfHiddenData.earlierVersions,
  ],
  properties: const [
    PdfProperty(name: 'Author', value: 'Example Author'),
    PdfProperty(name: 'Producer', value: null),
  ],
  earlierVersions: 1,
);

class _FakeBackend implements PrivacyBackend {
  /// What [inspect] answers, in order; the last one repeats.
  final answers = <PdfInspection>[];
  final inspected = <String>[];
  final cleaned = <PdfClean>[];
  BridgeErrorKind? cleanFails;
  BridgeErrorKind? inspectFails;
  final saved = <String>[];
  final discarded = <String>[];

  @override
  Future<PdfInspection> inspect(String path, ViewerCancel cancel) async {
    inspected.add(path);
    final kind = inspectFails;
    if (kind != null) throw BridgeError(kind: kind, message: 'test');
    return answers.length > 1 ? answers.removeAt(0) : answers.single;
  }

  @override
  Future<ResultPdf> clean(
    String path,
    PdfClean clean,
    ViewerCancel cancel,
  ) async {
    cleaned.add(clean);
    final kind = cleanFails;
    if (kind != null) throw BridgeError(kind: kind, message: 'test');
    return const ResultPdf(path: '/private/results/clean.pdf', bytes: 3000);
  }

  @override
  Future<bool> save(ResultPdf result, String name) async {
    saved.add(name);
    return true;
  }

  @override
  void discard(ResultPdf result) => discarded.add(result.path);
}

void main() {
  late _FakeBackend backend;
  late _FakeCopy copy;

  setUp(() {
    backend = _FakeBackend();
    copy = _FakeCopy('/private/picked/report.pdf');
  });

  Future<void> show(WidgetTester tester) async {
    // A tall phone: every card of the report on screen.
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final picked = await _picked(copy, 'Report.pdf');
    await tester.pumpWidget(ProviderScope(
      overrides: [
        privacyBackendProvider.overrideWithValue(backend),
        documentPickerProvider.overrideWithValue(_QueuePicker([picked])),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const PrivacyScreen()),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Choose PDF'));
    await tester.pumpAndSettle();
  }

  bool isOn(WidgetTester tester, PrivacyPart part) => tester
      .widget<SwitchListTile>(find.widgetWithText(SwitchListTile, part.title))
      .value;

  test('the copy is named after the original', () {
    expect(cleanFileName('Lease.PDF'), 'Lease (clean).pdf');
    expect(cleanFileName(null), 'Document (clean).pdf');
  });

  test('parts are found from what the check reports', () {
    expect(foundParts(_everything), PrivacyPart.values);
    expect(foundParts(inspection()), isEmpty);
    expect(
      foundParts(inspection(hidden: const [PdfHiddenData.signature])),
      isEmpty,
    );
    expect(
      defaultParts(PrivacyPart.values),
      {PrivacyPart.metadata, PrivacyPart.attachments, PrivacyPart.active},
    );
  });

  testWidgets('what was found is listed, with the properties\' values',
      (tester) async {
    backend.answers.add(_everything);
    await show(tester);

    expect(backend.inspected, ['/private/picked/report.pdf']);
    expect(find.text('Found in this PDF'), findsOneWidget);
    for (final part in PrivacyPart.values) {
      expect(find.text(part.title), findsOneWidget, reason: part.name);
    }
    expect(find.textContaining('Example Author'), findsOneWidget);
    expect(find.textContaining('(cannot be shown)'), findsOneWidget);
    expect(find.textContaining('More metadata, stored as XMP'), findsOneWidget);
    expect(find.textContaining('Scripts'), findsWidgets);
    expect(find.text(earlierVersionsMessage(1)!), findsOneWidget);

    // Comments and links are content: kept unless the user says otherwise.
    expect(isOn(tester, PrivacyPart.metadata), isTrue);
    expect(isOn(tester, PrivacyPart.comments), isFalse);
    expect(isOn(tester, PrivacyPart.links), isFalse);
  });

  testWidgets('the clean copy leaves out what is chosen, checked again',
      (tester) async {
    backend.answers
      ..add(_everything)
      // The copy: only the comments and the link are left.
      ..add(inspection(
        active: const [DocumentNotice.webLinks],
        hidden: const [PdfHiddenData.comments],
      ));
    await show(tester);
    await tester.tap(find.text(PrivacyPart.attachments.title));
    await tester.pumpAndSettle();
    expect(isOn(tester, PrivacyPart.attachments), isFalse);
    await tester.tap(find.text(PrivacyPart.attachments.title));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Make clean copy'));
    await tester.pumpAndSettle();
    final sent = backend.cleaned.single;
    expect(
      (sent.metadata, sent.active, sent.attachments, sent.links, sent.comments),
      (true, true, true, false, false),
    );
    expect(backend.inspected.last, '/private/results/clean.pdf');
    expect(find.text('Your clean copy is ready'), findsOneWidget);
    expect(find.text('Removed'), findsOneWidget);
    expect(find.text('• Earlier versions'), findsOneWidget);
    expect(find.text('• ${PrivacyPart.metadata.title}'), findsOneWidget);
    expect(find.text('Kept, as you chose'), findsOneWidget);
    expect(find.text('• ${PrivacyPart.links.title}'), findsOneWidget);
    expect(find.textContaining("couldn't be removed"), findsNothing);

    await tester.tap(find.text('Save to device'));
    await tester.pumpAndSettle();
    expect(backend.saved, ['Report (clean).pdf']);
    expect(find.text(savedMessage), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(backend.discarded, ['/private/results/clean.pdf']);
    expect(copy.closed, 1);
  });

  testWidgets('what could not be removed is said, never hidden',
      (tester) async {
    backend.answers
      ..add(_everything)
      ..add(inspection(active: const [DocumentNotice.scripts]));
    await show(tester);
    await tester.tap(find.text('Make clean copy'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining("couldn't be removed: ${PrivacyPart.active.title}"),
      findsOneWidget,
    );
  });

  testWidgets('a clean PDF has nothing to clean', (tester) async {
    backend.answers.add(inspection());
    await show(tester);
    expect(find.text(nothingFoundTitle), findsOneWidget);
    expect(find.text('Make clean copy'), findsNothing);
  });

  testWidgets('only earlier versions can still be cleaned away',
      (tester) async {
    backend.answers.add(inspection(
      hidden: const [PdfHiddenData.earlierVersions],
      earlierVersions: 3,
    ));
    await show(tester);
    expect(find.text(earlierVersionsMessage(3)!), findsOneWidget);
    final button = tester.widget<FilledButton>(
      find.ancestor(
        of: find.text('Make clean copy'),
        matching: find.byWidgetPredicate((widget) => widget is FilledButton),
      ),
    );
    expect(button.onPressed, isNotNull);
  });

  testWidgets('a signed PDF warns that the copy is not signed', (tester) async {
    backend.answers.add(inspection(
      hidden: const [PdfHiddenData.properties, PdfHiddenData.signature],
      properties: const [PdfProperty(name: 'Title', value: 'Contract')],
    ));
    await show(tester);
    expect(find.text(signedMessage), findsOneWidget);
  });

  testWidgets('a refused PDF says why', (tester) async {
    backend.answers.add(inspection(refusal: RefusalReason.notPdf));
    await show(tester);
    expect(find.textContaining("isn't a PDF"), findsWidgets);
    expect(find.text('Make clean copy'), findsNothing);
  });

  testWidgets('a failed copy goes back to the report', (tester) async {
    backend.answers.add(_everything);
    backend.cleanFails = BridgeErrorKind.timedOut;
    await show(tester);
    await tester.tap(find.text('Make clean copy'));
    await tester.pumpAndSettle();
    expect(find.text("Couldn't make a clean copy"), findsOneWidget);
    expect(
      find.text(privacyFailureReason(BridgeErrorKind.timedOut)),
      findsOneWidget,
    );
    await tester.tap(find.text('Back'));
    await tester.pumpAndSettle();
    expect(find.text('Found in this PDF'), findsOneWidget);
  });

  testWidgets('a failed check says so', (tester) async {
    backend.inspectFails = BridgeErrorKind.unreadable;
    await show(tester);
    expect(find.text("Couldn't check this PDF"), findsOneWidget);
  });
}
