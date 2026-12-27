import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/app.dart';
import 'package:paperwarden/screens/files_screen.dart';
import 'package:paperwarden/screens/convert_screen.dart';
import 'package:paperwarden/screens/home_screen.dart';
import 'package:paperwarden/screens/images_to_pdf_screen.dart';
import 'package:paperwarden/screens/merge_screen.dart';
import 'package:paperwarden/screens/pdf_tool_screen.dart';
import 'package:paperwarden/screens/organize_screen.dart';
import 'package:paperwarden/screens/privacy_screen.dart';
import 'package:paperwarden/screens/redact_screen.dart';
import 'package:paperwarden/screens/sign_screen.dart';
import 'package:paperwarden/screens/scan_screen.dart';
import 'package:paperwarden/screens/security_screen.dart';
import 'package:paperwarden/screens/tools_screen.dart';
import 'package:paperwarden/widgets/grouped_list.dart';
import 'package:paperwarden/widgets/quick_action.dart';

Finder _quickAction(String label) => find.ancestor(
      of: find.text(label),
      matching: find.byType(QuickAction),
    );

Future<void> _openTools(WidgetTester tester) async {
  await tester.tap(find.descendant(
    of: find.byType(NavigationBar),
    matching: find.text('Tools'),
  ));
  await tester.pumpAndSettle();
}

void main() {
  group('Home', () {
    testWidgets('offers Scan, Files and Convert quick actions', (tester) async {
      await tester.pumpWidget(const ProviderScope(child: PaperWardenApp()));

      expect(find.text('Quick actions'), findsOneWidget);
      for (final label in ['Scan', 'Files', 'Convert']) {
        expect(_quickAction(label), findsOneWidget, reason: label);
      }
    });

    testWidgets('the Files quick action opens the Files tab', (tester) async {
      await tester.pumpWidget(const ProviderScope(child: PaperWardenApp()));

      await tester.tap(_quickAction('Files'));
      await tester.pumpAndSettle();

      expect(find.byType(FilesScreen), findsOneWidget);
      expect(find.byType(HomeScreen), findsNothing);
    });

    testWidgets('the Scan quick action opens the scanner', (tester) async {
      await tester.pumpWidget(const ProviderScope(child: PaperWardenApp()));

      await tester.tap(_quickAction('Scan'));
      await tester.pumpAndSettle();

      expect(find.byType(ScanScreen), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(HomeScreen), findsOneWidget);
    });

    testWidgets('Convert opens the converter', (tester) async {
      await tester.pumpWidget(const ProviderScope(child: PaperWardenApp()));
      await tester.tap(_quickAction('Convert'));
      await tester.pumpAndSettle();

      expect(find.byType(ConvertScreen), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(HomeScreen), findsOneWidget);
    });

    testWidgets('Recent documents starts empty', (tester) async {
      await tester.pumpWidget(const ProviderScope(child: PaperWardenApp()));

      expect(find.text('Recent documents'), findsOneWidget);
      expect(find.text('No recent documents'), findsOneWidget);
    });
  });

  group('Tools', () {
    const built = [
      'Convert',
      'Merge PDFs',
      'Scan',
      'Images to PDF',
      'Organize pages',
      'Recognize text',
      'Redact',
      'Fill in form',
      'Sign',
      'Privacy',
      'Security check',
      'Batch',
      'Compress',
      'Rotate pages',
      'Extract pages',
      'Add password',
      'Remove password',
      'Repair PDF',
    ];

    testWidgets('shows the privacy banner and every tool', (tester) async {
      await tester.pumpWidget(const ProviderScope(child: PaperWardenApp()));
      await _openTools(tester);

      expect(find.text('Everything you need for documents.'), findsOneWidget);
      expect(find.text('Private by design.'), findsOneWidget);
      for (final tool in built) {
        expect(
          find.descendant(
            of: find.byType(ToolsScreen),
            matching: find.text(tool),
          ),
          findsOneWidget,
          reason: tool,
        );
      }
    });

    testWidgets('every tool is built: none is coming soon', (tester) async {
      await tester.pumpWidget(const ProviderScope(child: PaperWardenApp()));
      await _openTools(tester);

      final rows = tester.widgetList<ListRow>(find.descendant(
        of: find.byType(ToolsScreen),
        matching: find.byType(ListRow),
      ));
      expect(rows.map((row) => row.title), built);
      expect(rows.any((row) => row.comingSoon), isFalse);
      expect(find.text('Coming soon'), findsNothing);
    });

    testWidgets('each PDF tool opens its screen', (tester) async {
      await tester.pumpWidget(const ProviderScope(child: PaperWardenApp()));
      await _openTools(tester);

      for (final tool in PdfTool.values) {
        final row = find.descendant(
          of: find.byType(ToolsScreen),
          matching: find.text(tool.title),
        );
        // To the middle, clear of the navigation bar at the bottom.
        await Scrollable.ensureVisible(tester.element(row), alignment: 0.5);
        await tester.pumpAndSettle();
        await tester.tap(row);
        await tester.pumpAndSettle();
        expect(
          tester.widget<PdfToolScreen>(find.byType(PdfToolScreen)).tool,
          tool,
        );
        expect(
            find.widgetWithText(OutlinedButton, 'Choose PDF'), findsOneWidget);
        await tester.pageBack();
        await tester.pumpAndSettle();
      }
    });

    testWidgets('Images to PDF opens its screen', (tester) async {
      await tester.pumpWidget(const ProviderScope(child: PaperWardenApp()));
      await _openTools(tester);

      final row = find.text('Images to PDF');
      await Scrollable.ensureVisible(tester.element(row), alignment: 0.5);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();

      expect(find.byType(ImagesToPdfScreen), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(ToolsScreen), findsOneWidget);
    });

    testWidgets('Organize pages opens its screen', (tester) async {
      await tester.pumpWidget(const ProviderScope(child: PaperWardenApp()));
      await _openTools(tester);

      final row = find.descendant(
        of: find.byType(ToolsScreen),
        matching: find.text('Organize pages'),
      );
      await Scrollable.ensureVisible(tester.element(row), alignment: 0.5);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();

      expect(find.byType(OrganizeScreen), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(ToolsScreen), findsOneWidget);
    });

    testWidgets('Redact opens its screen', (tester) async {
      await tester.pumpWidget(const ProviderScope(child: PaperWardenApp()));
      await _openTools(tester);

      final row = find.descendant(
        of: find.byType(ToolsScreen),
        matching: find.text('Redact'),
      );
      await Scrollable.ensureVisible(tester.element(row), alignment: 0.5);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();

      expect(find.byType(RedactScreen), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(ToolsScreen), findsOneWidget);
    });

    testWidgets('Sign opens its screen', (tester) async {
      await tester.pumpWidget(const ProviderScope(child: PaperWardenApp()));
      await _openTools(tester);

      final row = find.descendant(
        of: find.byType(ToolsScreen),
        matching: find.text('Sign'),
      );
      await Scrollable.ensureVisible(tester.element(row), alignment: 0.5);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();

      expect(find.byType(SignScreen), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(ToolsScreen), findsOneWidget);
    });

    testWidgets('Privacy opens its screen', (tester) async {
      await tester.pumpWidget(const ProviderScope(child: PaperWardenApp()));
      await _openTools(tester);

      final row = find.descendant(
        of: find.byType(ToolsScreen),
        matching: find.text('Privacy'),
      );
      await Scrollable.ensureVisible(tester.element(row), alignment: 0.5);
      await tester.pumpAndSettle();
      await tester.tap(row);
      await tester.pumpAndSettle();

      expect(find.byType(PrivacyScreen), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(ToolsScreen), findsOneWidget);
    });

    testWidgets('Merge PDFs opens the merge screen', (tester) async {
      await tester.pumpWidget(const ProviderScope(child: PaperWardenApp()));
      await _openTools(tester);

      await tester.tap(find.text('Merge PDFs'));
      await tester.pumpAndSettle();

      expect(find.byType(MergeScreen), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(ToolsScreen), findsOneWidget);
    });
  });

  group('On iOS, which has no service for the engines', () {
    final ios = TargetPlatformVariant.only(TargetPlatform.iOS);

    testWidgets('Scan and Convert say so and do not open', (tester) async {
      await tester.pumpWidget(const ProviderScope(child: PaperWardenApp()));

      expect(find.text('Not on iPhone yet'), findsNWidgets(2));
      for (final label in ['Scan', 'Convert']) {
        await tester.tap(_quickAction(label), warnIfMissed: false);
        await tester.pumpAndSettle();
        expect(find.byType(HomeScreen), findsOneWidget, reason: label);
      }
      await tester.tap(_quickAction('Files'));
      await tester.pumpAndSettle();
      expect(find.byType(FilesScreen), findsOneWidget);
    }, variant: ios);

    testWidgets('every tool but Security check says so', (tester) async {
      await tester.pumpWidget(const ProviderScope(child: PaperWardenApp()));
      await _openTools(tester);

      final rows = tester
          .widgetList<ListRow>(find.descendant(
            of: find.byType(ToolsScreen),
            matching: find.byType(ListRow),
          ))
          .toList();
      expect(rows, hasLength(18));
      expect(
        [
          for (final row in rows)
            if (row.notHere == null) row.title
        ],
        ['Security check'],
      );

      await tester.tap(find.text('Merge PDFs'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(find.byType(MergeScreen), findsNothing);

      final check = find.text('Security check');
      await Scrollable.ensureVisible(tester.element(check), alignment: 0.5);
      await tester.pumpAndSettle();
      await tester.tap(check);
      await tester.pumpAndSettle();
      expect(find.byType(SecurityScreen), findsOneWidget);
    }, variant: ios);
  });
}
