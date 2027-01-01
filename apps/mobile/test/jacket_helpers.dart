import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/widgets/jacket.dart';
import 'package:paperwarden/widgets/paper.dart';

/// The jacket's button that reads [label].
Finder jacketButton(String label) => find.descendant(
      of: find.byType(JacketBar),
      matching: find.widgetWithText(InkWell, label),
    );

/// The jacket's button that reads [label], or the link that does.
Finder actionButton(String label) {
  final jacket = jacketButton(label);
  if (jacket.evaluate().isNotEmpty) return jacket;
  return find.descendant(
    of: find.widgetWithText(LinkButton, label),
    matching: find.byType(InkWell),
  );
}

/// Whether the action [label] can be pressed.
bool canPress(WidgetTester tester, String label) =>
    tester.widget<InkWell>(actionButton(label)).onTap != null;

/// Presses the action [label] and waits for what follows.
Future<void> press(WidgetTester tester, String label) async {
  final button = actionButton(label);
  await tester.ensureVisible(button);
  await tester.pumpAndSettle();
  await tester.tap(button);
  await tester.pumpAndSettle();
}

/// Whether the row [title] is ticked.
bool isTicked(WidgetTester tester, String title) =>
    tester.widget<TickRow>(find.widgetWithText(TickRow, title)).on;

/// What a result's facts say for [name].
String factOf(WidgetTester tester, String name) => tester
    .widgetList<FactRow>(find.byType(FactRow))
    .singleWhere((row) => row.name == name)
    .value;

/// Goes back as the phone does, and answers the question about unsaved
/// results with [answer] if there is one.
Future<void> goBack(WidgetTester tester, {String? answer}) async {
  await tester.binding.handlePopRoute();
  await tester.pumpAndSettle();
  if (answer == null) return;
  expect(find.text('Leave without saving?'), findsOneWidget);
  await press(tester, answer);
}

/// Page [number] in a grid of pages.
Finder gridPage(int number) => find.byWidgetPredicate(
      (widget) =>
          widget is PageChoice &&
          (widget.semanticLabel ?? widget.label)
              .startsWith(RegExp('Page $number(?![0-9])')),
    );

/// Taps page [number] and chooses [act] for it.
Future<void> actOnPage(WidgetTester tester, int number, String act) async {
  await tester.tap(gridPage(number));
  await tester.pumpAndSettle();
  await tester.tap(find.text(act));
  await tester.pumpAndSettle();
}

/// Opens the settings from the gear.
Future<void> openSettings(WidgetTester tester) async {
  await tester.tap(find.byTooltip('Settings'));
  await tester.pumpAndSettle();
}

/// Goes to [label], one of the two standing places on the jacket.
Future<void> openTab(WidgetTester tester, String label) async {
  await tester.tap(tabNamed(label));
  await tester.pumpAndSettle();
}

Finder tabNamed(String label) => find.descendant(
      of: find.byType(JacketTabs),
      matching: find.text(label),
    );

/// Scrolls [finder] to the middle of its list, clear of the jacket.
Future<void> reveal(WidgetTester tester, Finder finder) async {
  if (finder.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      finder,
      200,
      scrollable: find.byType(Scrollable).first,
    );
  }
  await Scrollable.ensureVisible(tester.element(finder), alignment: 0.5);
  await tester.pumpAndSettle();
}

/// Scrolls to [finder], then taps it.
Future<void> revealAndTap(WidgetTester tester, Finder finder) async {
  await reveal(tester, finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}
