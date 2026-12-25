import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../history/history.dart';
import '../library/document_list.dart' show dayLabel;
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/empty_state.dart';
import '../widgets/grouped_list.dart';

/// The job history: which tools made what the user saved, and when.
class HistoryScreen extends ConsumerWidget {
  const HistoryScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Read again whenever the history changes.
    ref.watch(historyProvider);
    final now = DateTime.now();
    return Scaffold(
      backgroundColor: context.palette.background,
      appBar: AppBar(title: const Text('Job history')),
      body: SafeArea(
        child: FutureBuilder(
          future: ref.read(historyRepositoryProvider).entries(),
          builder: (context, snapshot) {
            final entries = snapshot.data;
            if (entries == null) return const SizedBox.shrink();
            if (entries.isEmpty) {
              return ListView(
                padding: const EdgeInsets.all(Space.lg),
                children: const [
                  EmptyState(
                    icon: Icons.history,
                    title: 'No entries',
                    message: 'What you save with a tool is listed here.',
                  ),
                ],
              );
            }
            return ListView.builder(
              padding: const EdgeInsets.all(Space.lg),
              itemCount: entries.length,
              itemBuilder: (context, index) {
                final entry = entries[index];
                return Padding(
                  padding: const EdgeInsets.only(bottom: Space.sm),
                  child: GroupedList(children: [
                    ListRow(
                      title: entry.operation,
                      subtitle: entry.name,
                      value: dayLabel(entry.at, now),
                    ),
                  ]),
                );
              },
            );
          },
        ),
      ),
    );
  }
}
