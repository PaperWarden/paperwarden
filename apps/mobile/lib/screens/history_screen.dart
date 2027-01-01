import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../history/history.dart';
import '../library/document_list.dart' show dayLabel;
import '../library/library.dart' show paperName;
import '../widgets/paper.dart';
import '../widgets/screens.dart';

/// The job history: which tools made what the user saved, and when.
class HistoryScreen extends ConsumerStatefulWidget {
  const HistoryScreen({super.key});

  @override
  ConsumerState<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends ConsumerState<HistoryScreen> {
  List<HistoryEntry>? _entries;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final entries = await ref.read(historyRepositoryProvider).entries();
    if (mounted) setState(() => _entries = entries);
  }

  Future<void> _clear() async {
    final clear = await askOnPaper(
      context,
      title: 'Clear job history?',
      message: 'This removes every entry from this phone for good.',
      yes: 'Clear',
      no: 'Cancel',
    );
    if (clear != true || !mounted) return;
    await ref.read(historyProvider.notifier).clear();
    if (mounted) say(context, 'Job history cleared');
  }

  @override
  Widget build(BuildContext context) {
    // Read again whenever the history changes.
    ref.listen(historyProvider, (_, __) => _load());
    final entries = _entries;
    final now = DateTime.now();
    final clock = MaterialLocalizations.of(context);
    final all = MediaQuery.alwaysUse24HourFormatOf(context);
    String time(DateTime at) => clock.formatTimeOfDay(
          TimeOfDay.fromDateTime(at),
          alwaysUse24HourFormat: all,
        );
    // Kept as seconds.
    DateTime at(int index) =>
        DateTime.fromMillisecondsSinceEpoch(entries![index].at * 1000);
    bool starts(int index) =>
        index == 0 ||
        dayLabel(entries![index].at, now) !=
            dayLabel(entries[index - 1].at, now);
    return SheetScreen(
      title: 'Job history',
      actions: [
        if (entries != null && entries.isNotEmpty)
          LinkButton('Clear', onPressed: _clear),
      ],
      slivers: [
        if (entries != null)
          SliverList.builder(
            itemCount: entries.length,
            itemBuilder: (context, index) {
              final entry = entries[index];
              final name = entry.name;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (starts(index))
                    SectionLabel(dayLabel(entries[index].at, now),
                        first: index == 0),
                  PaperRow(
                    title: entry.operation,
                    note: name == null ? null : paperName(name),
                    value: time(at(index)),
                  ),
                ],
              );
            },
          ),
      ],
      children: [
        if (entries != null && entries.isEmpty)
          const Text('What you save with a tool is listed here.'),
      ],
    );
  }
}
