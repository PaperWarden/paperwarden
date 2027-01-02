import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/history/history.dart';
import 'package:paperwarden/screens/history_screen.dart';
import 'package:paperwarden/screens/settings_screen.dart';
import 'package:paperwarden/theme/app_theme.dart';
import 'package:paperwarden/widgets/paper.dart';

import 'jacket_helpers.dart';

/// An in-memory stand-in for the core's database, recording every change.
class FakeHistory implements HistoryRepository {
  FakeHistory({this.enabled = true, this.fileNames = true, this.count = 3}) {
    for (var n = 1; n <= count; n++) {
      saved.add(HistoryEntry(operation: 'Merge PDFs', name: 'P$n.pdf', at: 0));
    }
  }

  bool enabled;
  bool fileNames;
  int count;
  final calls = <String>[];

  @override
  Future<HistoryState> load() async =>
      HistoryState(enabled: enabled, fileNames: fileNames, count: count);

  @override
  Future<void> setEnabled(bool value) async {
    calls.add('enabled=$value');
    enabled = value;
  }

  @override
  Future<void> setFileNames(bool keep) async {
    calls.add('fileNames=$keep');
    fileNames = keep;
  }

  @override
  Future<void> clear() async {
    calls.add('clear');
    count = 0;
    saved.clear();
  }

  final saved = <HistoryEntry>[];

  @override
  Future<void> recordSaved(String tool, String name) async {
    if (!enabled) return;
    count++;
    saved.insert(0, HistoryEntry(operation: tool, name: name, at: 0));
  }

  @override
  Future<List<HistoryEntry>> entries() async => saved;
}

class BrokenHistory implements HistoryRepository {
  @override
  Future<HistoryState> load() => Future.error(StateError('newer database'));
  @override
  Future<void> setEnabled(bool enabled) async {}
  @override
  Future<void> setFileNames(bool keep) async {}
  @override
  Future<void> clear() async {}
  @override
  Future<void> recordSaved(String tool, String name) async {}
  @override
  Future<List<HistoryEntry>> entries() async => const [];
}

Future<void> _pump(
  WidgetTester tester,
  HistoryRepository repository, {
  ThemeData? theme,
}) async {
  // Tall enough for the whole of Settings.
  tester.view.physicalSize = const Size(2400, 6000);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(
    overrides: [historyRepositoryProvider.overrideWithValue(repository)],
    child: MaterialApp(
      theme: theme ?? AppTheme.light(),
      home: const Scaffold(body: SettingsScreen()),
    ),
  ));
  await tester.pumpAndSettle();
}

Finder _row(String title) => find.byWidgetPredicate(
      (widget) => switch (widget) {
        TickRow(title: final name) ||
        PaperRow(title: final name) =>
          name == title,
        _ => false,
      },
    );

/// Scrolls the row into view, then taps it.
Future<void> _tapRow(WidgetTester tester, String title) async {
  await tester.ensureVisible(_row(title));
  await tester.pumpAndSettle();
  await tester.tap(_row(title));
  await tester.pumpAndSettle();
}

TickRow _tick(WidgetTester tester, String title) =>
    tester.widget<TickRow>(_row(title));

/// Goes to the list of jobs, where it can be cleared.
Future<void> _openList(WidgetTester tester) => _tapRow(tester, 'Job history');

void main() {
  testWidgets('shows the current controls and entry count', (tester) async {
    await _pump(tester, FakeHistory(fileNames: false));

    expect(_tick(tester, 'Keep job history').on, isTrue);
    expect(_tick(tester, 'Include file names').on, isFalse);
    expect(tester.widget<PaperRow>(_row('Job history')).link, 'View');
  });

  testWidgets('turning history off stores it and locks the names',
      (tester) async {
    final history = FakeHistory();
    await _pump(tester, history);

    await _tapRow(tester, 'Keep job history');

    expect(history.calls, ['enabled=false']);
    expect(_tick(tester, 'Keep job history').on, isFalse);
    expect(_tick(tester, 'Include file names').onChanged, isNull);
    await _tapRow(tester, 'Include file names');
    expect(history.calls, ['enabled=false'], reason: 'locked while off');
  });

  testWidgets('hiding file names is stored', (tester) async {
    final history = FakeHistory();
    await _pump(tester, history);

    await _tapRow(tester, 'Include file names');

    expect(history.calls, ['fileNames=false']);
    expect(_tick(tester, 'Include file names').on, isFalse);
  });

  testWidgets('clearing asks first and can be cancelled', (tester) async {
    final history = FakeHistory();
    await _pump(tester, history);

    await _openList(tester);
    await tester.tap(find.text('Clear'));
    await tester.pumpAndSettle();
    expect(find.text('Clear job history?'), findsOneWidget);
    await press(tester, 'Cancel');

    expect(history.calls, isEmpty);
    expect(find.text('Merge PDFs'), findsNWidgets(3));
  });

  testWidgets('clearing empties the history and says so', (tester) async {
    final history = FakeHistory(count: 1);
    await _pump(tester, history);
    await _openList(tester);
    expect(find.text('P1'), findsOneWidget);
    await tester.tap(find.text('Clear'));
    await tester.pumpAndSettle();
    await press(tester, 'Clear');

    expect(history.calls, ['clear']);
    expect(
        find.text('What you save with a tool is listed here.'), findsOneWidget);
    expect(find.text('Job history cleared'), findsOneWidget);
    await goBack(tester);
    expect(tester.widget<PaperRow>(_row('Job history')).value, 'No entries');
  });

  testWidgets('an empty history has nothing to open or clear', (tester) async {
    final history = FakeHistory(count: 0);
    await _pump(tester, history);

    await _openList(tester);

    expect(find.byType(HistoryScreen), findsNothing);
    expect(history.calls, isEmpty);
  });

  testWidgets('an unavailable database is shown, not hidden', (tester) async {
    await _pump(tester, BrokenHistory());

    expect(
      find.text('History settings are unavailable right now.'),
      findsOneWidget,
    );
    expect(_row('Keep job history'), findsNothing);
    expect(_row('Include file names'), findsNothing);
  });

  testWidgets('the rows announce their state to screen readers',
      (tester) async {
    final semantics = tester.ensureSemantics();
    await _pump(tester, FakeHistory(fileNames: false));
    await reveal(tester, _row('Keep job history'));

    expect(
      tester.getSemantics(find.text('Keep job history')),
      isSemantics(
        isToggled: true,
        hasToggledState: true,
        isEnabled: true,
        hasEnabledState: true,
        isFocusable: true,
        hasTapAction: true,
        hasFocusAction: true,
        label: 'Keep job history\nWhich tools you used, and when',
      ),
    );
    expect(
      tester.getSemantics(find.text('Include file names')).label,
      contains('also removes names already saved'),
    );
    semantics.dispose();
  });

  for (final (name, theme) in [
    ('light', AppTheme.light()),
    ('dark', AppTheme.dark()),
  ]) {
    testWidgets('the history controls meet text contrast in $name theme',
        (tester) async {
      await _pump(tester, FakeHistory(), theme: theme);
      await expectLater(tester, meetsGuideline(textContrastGuideline));
    });
  }
}
