import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../library/document_list.dart';
import '../library/library.dart';
import '../platform_support.dart';
import '../shell/app_shell.dart';
import '../widgets/empty_state.dart';
import '../widgets/hero_card.dart';
import '../widgets/page_scaffold.dart';
import '../widgets/quick_action.dart';
import '../widgets/section_heading.dart';
import '../widgets/trust_footer.dart';
import 'convert_screen.dart';
import 'files_screen.dart' show emptyLibraryMessage;
import 'scan_screen.dart';

/// Most recent documents shown on Home.
const recentOnHome = 5;

/// Home tab: quick actions and recently opened documents.
///
/// Scan opens the scanner (#117) and Convert the converter (#126).
/// Recent documents are the last few in the library (ADR-0009); Files has all.
class HomeScreen extends ConsumerWidget {
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final library = ref.watch(libraryProvider).value ?? const LibraryState();
    return PageScaffold(
      title: 'Your documents, under control.',
      footer: const TrustFooter('Processed on this device'),
      children: [
        HeroCard(
          title: 'Quick actions',
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: QuickAction(
                  icon: Icons.document_scanner_outlined,
                  label: 'Scan',
                  notHere: hasEngineService ? null : notOnIphone,
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const ScanScreen(),
                    ),
                  ),
                ),
              ),
              Expanded(
                child: QuickAction(
                  icon: Icons.description_outlined,
                  label: 'Files',
                  onTap: () => ShellScope.select(context, AppTab.files),
                ),
              ),
              Expanded(
                child: QuickAction(
                  icon: Icons.sync,
                  label: 'Convert',
                  notHere: hasEngineService ? null : notOnIphone,
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const ConvertScreen(),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        const SectionHeading('Recent documents'),
        if (library.documents.isEmpty)
          EmptyState(
            icon: Icons.history,
            title: 'No recent documents',
            message: emptyLibraryMessage(library),
          )
        else
          DocumentList(library.documents.take(recentOnHome).toList()),
      ],
    );
  }
}
