import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/library/library.dart';
import 'package:paperwarden/theme/app_theme.dart';
import 'package:paperwarden/widgets/jacket.dart';
import 'package:paperwarden/widgets/paper.dart';

import 'jacket_helpers.dart';

Widget _host(Widget child, {double text = 1}) => MaterialApp(
      theme: AppTheme.light(),
      home: MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(text)),
        child: Scaffold(body: Align(child: child)),
      ),
    );

void main() {
  testWidgets('a row opens, and one that is off says so', (tester) async {
    final semantics = tester.ensureSemantics();
    var taps = 0;
    await tester.pumpWidget(_host(Column(children: [
      PaperRow(title: 'Papers', link: 'View', onTap: () => taps++),
      PaperRow(title: 'Merge', off: 'Not on iPhone yet', onTap: () => taps++),
    ])));
    await tester.tap(find.text('Papers'));
    expect(taps, 1);
    await tester.tap(find.text('Merge'), warnIfMissed: false);
    expect(taps, 1);
    expect(find.textContaining('Not on iPhone yet'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('a jacket button turns on press and only works when it can',
      (tester) async {
    var saved = 0;
    await tester.pumpWidget(_host(JacketBar(
      JacketAction('Save', () => saved++),
      second: const JacketAction('View', null),
    )));
    expect(canPress(tester, 'View'), isFalse);
    await press(tester, 'Save');
    expect(saved, 1);
    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
  });

  testWidgets('of several choices one is read as chosen', (tester) async {
    final semantics = tester.ensureSemantics();
    var chosen = 'A';
    await tester.pumpWidget(StatefulBuilder(
      builder: (context, setState) => _host(
        CellBar(
          values: const ['A', 'B'],
          label: (value) => value,
          chosen: chosen,
          onChosen: (value) => setState(() => chosen = value),
        ),
      ),
    ));
    await tester.tap(find.text('B'));
    await tester.pumpAndSettle();
    expect(chosen, 'B');
    semantics.dispose();
  });

  testWidgets('names are shown without .pdf', (tester) async {
    expect(paperName('Lease.pdf'), 'Lease');
    expect(paperName('Lease.PDF'), 'Lease');
    expect(paperName('.pdf'), isNotEmpty);
    expect(paperName('Notes'), 'Notes');
  });

  for (final width in [320.0, 360.0]) {
    testWidgets('pieces fit $width wide with twice the text', (tester) async {
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_host(
        text: 2,
        SingleChildScrollView(
          child: Column(
            children: [
              PaperRow(
                title: 'Several PDFs at once',
                note: 'The same thing done to each of them',
                link: 'Choose',
                onTap: () {},
              ),
              TickRow(
                title: 'Remove hidden details',
                note: 'Author, comments, attached files and scripts',
                on: true,
                onChanged: (_) {},
              ),
              ChoiceRow(
                title: 'Balanced',
                note: 'Sharp on screen and in print',
                chosen: true,
                onTap: () {},
              ),
              const FactRow('Hidden details', 'Partly removed', bad: true),
              JacketBar(
                JacketAction('Make protected copy', () {}),
                second: JacketAction('Find for me', () {}),
              ),
              JacketTabs(
                tools: false,
                onPapers: () {},
                onTools: () {},
                onScan: () {},
              ),
            ],
          ),
        ),
      ));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('two jacket buttons take only the height they need',
      (tester) async {
    for (final text in [1.0, 2.0]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(text)),
            child: Scaffold(
              bottomNavigationBar: JacketBar(
                JacketAction('Save to device', () {}),
                second: JacketAction('View', () {}),
              ),
            ),
          ),
        ),
      );
      expect(tester.getSize(find.byType(JacketBar)).height, lessThan(220));
    }
  });

  testWidgets('the tabs take only the height they need', (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(),
      home: Scaffold(
        bottomNavigationBar: JacketTabs(
          tools: false,
          onPapers: () {},
          onTools: () {},
          onScan: () {},
        ),
      ),
    ));
    expect(tester.getSize(find.byType(JacketTabs)).height, lessThan(140));
  });
}
