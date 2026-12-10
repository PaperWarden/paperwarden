import 'package:flutter/material.dart';

import 'merge_screen.dart';

import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/grouped_list.dart';
import '../widgets/hero_card.dart';
import '../widgets/page_scaffold.dart';
import '../widgets/trust_footer.dart';

/// Tools tab: the document capabilities PaperWarden is building.
///
/// A tool is "Coming soon" until its engine passes feasibility and its
/// corpus lands (`PRODUCT_INVARIANTS.md` 12). The built ones open their
/// screen.
class ToolsScreen extends StatelessWidget {
  const ToolsScreen({super.key});

  /// Tools that work, with the screen each opens.
  static final _built = [
    (
      Icons.merge_type,
      'Merge PDFs',
      'Combine PDFs into one',
      (BuildContext context) => const MergeScreen(),
    ),
  ];

  static const _tools = [
    (Icons.sync, 'Convert', 'Export between formats'),
    (Icons.picture_as_pdf_outlined, 'PDF Tools', 'Split, compress'),
    (Icons.document_scanner_outlined, 'Scan & OCR', 'Scan and recognize text'),
    (Icons.privacy_tip_outlined, 'Privacy', 'Sanitize, redact, inspect'),
    (Icons.draw_outlined, 'Sign', 'Add and place signatures'),
  ];

  @override
  Widget build(BuildContext context) {
    final accent = context.palette.accent;
    return PageScaffold(
      title: 'Tools',
      subtitle: 'Everything you need for documents.',
      footer: const TrustFooter('Processed on this device'),
      children: [
        const HeroCard(
          icon: Icons.shield_outlined,
          title: 'Private by design.',
          body: 'Offline tools for viewing, converting and protecting files.',
        ),
        const SizedBox(height: Space.lg),
        GroupedList(
          children: [
            for (final (icon, title, subtitle, screen) in _built)
              ListRow(
                leading: Icon(icon, color: accent),
                title: title,
                subtitle: subtitle,
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: screen),
                ),
              ),
            for (final (icon, title, subtitle) in _tools)
              ListRow(
                leading: Icon(icon, color: accent),
                title: title,
                subtitle: subtitle,
                comingSoon: true,
              ),
          ],
        ),
      ],
    );
  }
}
