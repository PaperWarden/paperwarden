import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/app.dart';
import 'package:paperwarden/screens/batch_screen.dart';
import 'package:paperwarden/screens/convert_screen.dart';
import 'package:paperwarden/screens/form_screen.dart';
import 'package:paperwarden/screens/images_to_pdf_screen.dart';
import 'package:paperwarden/screens/merge_screen.dart';
import 'package:paperwarden/screens/ocr_screen.dart';
import 'package:paperwarden/screens/organize_screen.dart';
import 'package:paperwarden/screens/pdf_tool_screen.dart';
import 'package:paperwarden/screens/privacy_screen.dart';
import 'package:paperwarden/screens/redact_screen.dart';
import 'package:paperwarden/screens/scan_screen.dart';
import 'package:paperwarden/screens/security_screen.dart';
import 'package:paperwarden/screens/sign_screen.dart';
import 'package:paperwarden/screens/tools_screen.dart';

import 'jacket_helpers.dart';

/// Every tool, in the order it is listed, with the screen it opens.
const _tools = <String, Type>{
  'Black out': RedactScreen,
  'Hidden details': PrivacyScreen,
  'Password': PdfToolScreen,
  'Security check': SecurityScreen,
  'Scan': ScanScreen,
  'Images to PDF': ImagesToPdfScreen,
  'Convert': ConvertScreen,
  'Read text': OcrScreen,
  'Organize': OrganizeScreen,
  'Merge': MergeScreen,
  'Extract': PdfToolScreen,
  'Rotate': PdfToolScreen,
  'Fill in form': FormScreen,
  'Sign': SignScreen,
  'Compress': PdfToolScreen,
  'Repair': PdfToolScreen,
  'Several PDFs at once': BatchScreen,
};

const _pdfTools = {
  'Password': PdfTool.protect,
  'Extract': PdfTool.extract,
  'Rotate': PdfTool.rotate,
  'Compress': PdfTool.compress,
  'Repair': PdfTool.repair,
};

Finder _tool(String label) => find.descendant(
      of: find.byType(ToolsScreen),
      matching: find.text(label),
    );

void main() {
  Future<void> start(WidgetTester tester) async {
    await tester.pumpWidget(const ProviderScope(child: PaperWardenApp()));
    await openTab(tester, 'Tools');
  }

  testWidgets('the tools stand in four groups', (tester) async {
    await start(tester);
    for (final group in ['Protect', 'Bring in', 'Pages', 'Finish']) {
      await reveal(tester, _tool(group));
      expect(_tool(group), findsOneWidget);
    }
    expect(find.textContaining('soon'), findsNothing);
  });

  for (final MapEntry(key: label, value: screen) in _tools.entries) {
    testWidgets('$label opens its screen', (tester) async {
      await start(tester);
      await revealAndTap(tester, _tool(label));
      expect(find.byType(screen), findsOneWidget);
      if (_pdfTools[label] case final tool?) {
        expect(
          tester.widget<PdfToolScreen>(find.byType(PdfToolScreen)).tool,
          tool,
        );
        expect(canPress(tester, 'Choose PDF'), isTrue);
      }
      await goBack(tester);
      expect(find.byType(ToolsScreen), findsOneWidget);
    });
  }

  testWidgets('on iPhone only Security check opens, and it says so',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      await start(tester);
      expect(find.text(mostNotOnIphone), findsOneWidget);
      await revealAndTap(tester, _tool('Merge'));
      expect(find.byType(MergeScreen), findsNothing);
      await revealAndTap(tester, _tool('Several PDFs at once'));
      expect(find.byType(BatchScreen), findsNothing);
      await revealAndTap(tester, _tool('Security check'));
      expect(find.byType(SecurityScreen), findsOneWidget);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
