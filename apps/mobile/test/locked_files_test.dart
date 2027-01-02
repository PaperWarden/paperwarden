// PDFs that ask for a password: turned away when they are chosen, before any
// choices are made for them, and named as such on Papers.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/document_picker.dart';
import 'package:paperwarden/documents/viewer_backend.dart';
import 'package:paperwarden/library/library.dart';
import 'package:paperwarden/screens/batch_screen.dart';
import 'package:paperwarden/screens/papers_screen.dart';
import 'package:paperwarden/screens/pdf_tool_screen.dart';
import 'package:paperwarden/screens/viewer_screen.dart'
    show documentPickerProvider, viewerBackendProvider;
import 'package:paperwarden/src/rust/api/document.dart';
import 'package:paperwarden/src/rust/api/probe.dart';
import 'package:paperwarden/theme/app_theme.dart';
import 'package:paperwarden/widgets/file_picking.dart';

import 'library_test.dart' show FakeLibrary;

class _Copy implements PrivateCopy {
  _Copy(this.destination);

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

/// Files whose name has "locked" in it ask for a password.
class _Viewer implements ViewerBackend {
  @override
  Future<DocumentCheck> check(String path, ViewerCancel cancel) async =>
      DocumentCheck(
        refusal:
            path.contains('locked') ? RefusalReason.passwordRequired : null,
        notices: const [],
      );

  @override
  Future<PageImage> render(
    String path, {
    required int page,
    required int maxWidth,
    required int maxHeight,
    required ViewerCancel cancel,
  }) =>
      throw const BridgeError(kind: BridgeErrorKind.refused, message: 'test');
}

class _Picker extends DocumentPicker {
  _Picker(this.files);

  final List<PickedPdf> files;

  @override
  Future<PickResult> pick() async => files.first;

  @override
  Future<PickedSeveral> pickSeveral(int limit) async =>
      PickedSeveral(files: files);

  @override
  Future<PickResult> openKept(String address) async => files.first;
}

/// A chosen file, through the real picker, so that closing it is seen.
Future<PickedPdf> _picked(_Copy copy, String name) async {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(
    pickerChannel,
    (call) async => call.method == 'pickedDir'
        ? '/private/picked'
        : {'result': 'picked', 'name': name},
  );
  final result = await DocumentPicker(prepare: (_) async => copy).pick();
  messenger.setMockMethodCallHandler(pickerChannel, null);
  return result as PickedPdf;
}

void main() {
  late _Copy locked;
  late _Copy plain;
  late List<PickedPdf> files;

  Future<void> show(WidgetTester tester, Widget screen) async {
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        documentPickerProvider.overrideWithValue(_Picker(files)),
        viewerBackendProvider.overrideWithValue(_Viewer()),
        libraryBackendProvider.overrideWithValue(FakeLibrary(const [
          LibraryDocument(
            id: 1,
            address: 'content://docs/1',
            name: 'Payslip.pdf',
            source: LibrarySource.opened,
            usedAt: 0,
            blackedOut: 0,
            cleaned: false,
            locked: false,
          ),
        ])),
      ],
      child: MaterialApp(theme: AppTheme.light(), home: screen),
    ));
    await tester.pumpAndSettle();
  }

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    locked = _Copy('/private/picked/locked.pdf');
    plain = _Copy('/private/picked/plain.pdf');
    files = [
      await _picked(locked, 'Payslip.pdf'),
      await _picked(plain, 'Letter.pdf'),
    ];
  });

  testWidgets('a tool turns a locked PDF away at once', (tester) async {
    await show(tester, const PdfToolScreen(tool: PdfTool.compress));
    await tester.tap(find.text('Choose PDF'));
    await tester.pumpAndSettle();
    expect(find.text(lockedFileMessage), findsOneWidget);
    expect(find.text('Choose PDF'), findsOneWidget);
    expect(locked.closed, 1);
  });

  testWidgets('the Password tool takes it, ready to remove its password',
      (tester) async {
    await show(tester, const PdfToolScreen(tool: PdfTool.protect));
    await tester.tap(find.text('Choose PDF'));
    await tester.pumpAndSettle();
    expect(find.text(lockedFileMessage), findsNothing);
    expect(find.text(PdfTool.unlock.action), findsWidgets);
    expect(find.text(PdfTool.protect.action), findsNothing);
    expect(locked.closed, 0);
  });

  testWidgets('of several, only the locked ones are left out', (tester) async {
    await show(tester, const BatchScreen());
    await tester.tap(find.text('Choose PDFs'));
    await tester.pumpAndSettle();
    expect(find.text('Letter'), findsOneWidget);
    expect(find.text('Payslip'), findsNothing);
    expect(find.text(lockedFilesMessage([files.first])), findsOneWidget);
    expect((locked.closed, plain.closed), (1, 0));
  });

  testWidgets('Papers says that a paper has a password', (tester) async {
    await show(tester, const Scaffold(body: PapersScreen()));
    expect(find.text(lockedPaper), findsOneWidget);
    expect(find.text(unreadablePaper), findsNothing);
  });
}
