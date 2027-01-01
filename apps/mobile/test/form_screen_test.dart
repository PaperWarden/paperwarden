import 'package:flutter/material.dart' hide FormField;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/form_backend.dart';
import 'package:paperwarden/documents/privacy_backend.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/screens/form_screen.dart';
import 'package:paperwarden/screens/privacy_screen.dart'
    show privacyBackendProvider;
import 'package:paperwarden/screens/viewer_screen.dart'
    show documentPickerProvider;
import 'package:paperwarden/src/rust/api/probe.dart';
import 'package:paperwarden/theme/app_theme.dart';

import 'jacket_helpers.dart';

class _Copy implements PrivateCopy {
  int closed = 0;
  @override
  String get destination => '/private/picked/form.pdf';
  @override
  int get maxBytes => 1 << 20;
  @override
  Future<int> verify() async => 4096;
  @override
  void close() => closed++;
}

class _Picker extends DocumentPicker {
  _Picker(this.copy) : super(prepare: (_) async => copy);
  final _Copy copy;

  @override
  Future<PickResult> pick() async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      pickerChannel,
      (call) async => call.method == 'pickedDir'
          ? '/private/picked'
          : {'result': 'picked', 'name': 'Tax.pdf'},
    );
    final result = await super.pick();
    messenger.setMockMethodCallHandler(pickerChannel, null);
    return result;
  }
}

class _Inspector implements PrivacyBackend {
  _Inspector(this.signed);
  final bool signed;

  @override
  Future<PdfInspection> inspect(String path, ViewerCancel cancel) async =>
      PdfInspection(
        active: const [],
        hidden: [if (signed) PdfHiddenData.signature],
        properties: const [],
        earlierVersions: 0,
        damaged: false,
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Backend implements FormBackend {
  _Backend(this.fields);

  final List<FormField> fields;
  final filled = <Map<int, String>>[];
  final saved = <String>[];
  final discarded = <String>[];
  BridgeErrorKind? fails;

  @override
  Future<List<FormField>> read(String path, ViewerCancel cancel) async =>
      fields;

  @override
  bool canWrite(String text) => !text.contains('ж');

  @override
  Future<ResultPdf> fill(
    String path,
    Map<int, String> answers,
    ViewerCancel cancel,
  ) async {
    filled.add(answers);
    if (fails case final kind?) throw BridgeError(kind: kind, message: 'test');
    return const ResultPdf(path: '/private/filled.pdf', bytes: 2048);
  }

  @override
  Future<bool> save(ResultPdf result, String name) async {
    saved.add(name);
    return true;
  }

  @override
  void discard(ResultPdf result) => discarded.add(result.path);
}

FormField _field(
  int id,
  String label, {
  FormFieldKind kind = FormFieldKind.text,
  int page = 1,
  bool editable = false,
  bool required = false,
  String value = '',
  List<String> options = const [],
}) =>
    FormField(
      id: id,
      page: page,
      kind: kind,
      multiline: false,
      maxChars: 0,
      editable: editable,
      required_: required,
      label: label,
      value: value,
      options: options,
    );

final _all = [
  _field(7, 'Full name', required: true, value: 'Old'),
  _field(2, '', page: 2),
  _field(3, 'I agree', page: 2, kind: FormFieldKind.check),
  _field(4, 'Country',
      page: 2,
      kind: FormFieldKind.choice,
      value: 'Poland',
      options: ['Poland', 'Hungary']),
  _field(5, 'Title',
      page: 2,
      kind: FormFieldKind.choice,
      editable: true,
      options: ['Dr', 'Prof']),
];

void main() {
  Future<_Copy> open(
    WidgetTester tester,
    _Backend backend, {
    bool signed = false,
    ThemeData? theme,
  }) async {
    tester.view.physicalSize = const Size(400, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final copy = _Copy();
    await tester.pumpWidget(ProviderScope(
      overrides: [
        formBackendProvider.overrideWithValue(backend),
        privacyBackendProvider.overrideWithValue(_Inspector(signed)),
        documentPickerProvider.overrideWithValue(_Picker(copy)),
      ],
      child: MaterialApp(
        theme: theme ?? AppTheme.light(),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const FormScreen()),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Choose PDF'));
    await tester.pumpAndSettle();
    return copy;
  }

  Finder fillButton() => jacketButton('Make filled copy');
  bool canFill(WidgetTester tester) => canPress(tester, 'Make filled copy');

  testWidgets('only changed answers are written, then saved', (tester) async {
    final backend = _Backend(_all);
    final copy = await open(tester, backend);
    expect(find.text('Page 1'), findsOneWidget);
    expect(find.text('Page 2'), findsOneWidget);
    expect(canFill(tester), isFalse, reason: 'nothing changed yet');

    await tester.enterText(
        find.widgetWithText(TextField, 'Full name (required)'), 'Ana');
    await tester.enterText(find.widgetWithText(TextField, 'Field 2'), 'x');
    await tester.enterText(find.widgetWithText(TextField, 'Field 2'), '');
    await tester.tap(find.text('I agree'));
    await tester.tap(find.text('Poland'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hungary').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Options for Title'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Prof'));
    await tester.pumpAndSettle();
    await tester.tap(fillButton());
    await tester.pumpAndSettle();

    expect(backend.filled, [
      {7: 'Ana', 3: '1', 4: 'Hungary', 5: 'Prof'},
    ]);
    await press(tester, 'Save to device');
    expect(backend.saved, ['Tax (filled in).pdf']);

    // Saved: Back leaves at once and cleans up.
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('open'), findsOneWidget);
    expect(backend.discarded, ['/private/filled.pdf']);
    expect(copy.closed, 1);
  });

  testWidgets('a letter that cannot be written is said at its field',
      (tester) async {
    final backend = _Backend(_all);
    await open(tester, backend);
    await tester.enterText(
        find.widgetWithText(TextField, 'Full name (required)'), 'жук');
    await tester.pumpAndSettle();
    expect(find.text(lettersMessage), findsOneWidget);
    expect(canFill(tester), isFalse);
  });

  testWidgets('leaving with unsaved answers asks first', (tester) async {
    await open(tester, _Backend(_all));
    await tester.tap(find.text('I agree'));
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Stay'));
    await tester.pumpAndSettle();
    expect(find.byType(FormScreen), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Leave'));
    await tester.pumpAndSettle();
    expect(find.byType(FormScreen), findsNothing);
  });

  testWidgets('leaving the filled copy asks once', (tester) async {
    await open(tester, _Backend(_all));
    await tester.enterText(
        find.widgetWithText(TextField, 'Full name (required)'), 'Ana');
    await tester.pumpAndSettle();
    await tester.tap(fillButton());
    await tester.pumpAndSettle();
    await goBack(tester, answer: 'Leave');
    expect(find.byType(FormScreen), findsNothing);
  });

  testWidgets('a failure keeps the answers', (tester) async {
    final backend = _Backend(_all)..fails = BridgeErrorKind.invalidInput;
    await open(tester, backend, signed: true);
    expect(find.textContaining(formSignedMessage), findsOneWidget);
    await tester.enterText(
        find.widgetWithText(TextField, 'Full name (required)'), 'Ana');
    await tester.pumpAndSettle();
    await tester.tap(fillButton());
    await tester.pumpAndSettle();
    expect(find.textContaining('too much text'), findsOneWidget);
    await press(tester, 'Back');
    expect(find.text('Ana'), findsOneWidget);
  });

  testWidgets('a PDF without fields says so', (tester) async {
    await open(tester, _Backend([]));
    expect(find.text(noFieldsTitle), findsOneWidget);
    expect(fillButton(), findsNothing);
  });

  for (final (name, theme) in [
    ('light', AppTheme.light()),
    ('dark', AppTheme.dark()),
  ]) {
    testWidgets('meets contrast and tap targets in $name', (tester) async {
      final handle = tester.ensureSemantics();
      await open(tester, _Backend(_all), theme: theme);
      await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
      await expectLater(tester, meetsGuideline(textContrastGuideline));
      handle.dispose();
    });
  }
}
