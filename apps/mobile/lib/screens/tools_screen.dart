import 'package:flutter/material.dart';

import 'batch_screen.dart';
import 'convert_screen.dart';
import 'form_screen.dart';
import 'images_to_pdf_screen.dart';
import 'merge_screen.dart';
import 'ocr_screen.dart';
import 'organize_screen.dart';
import 'pdf_tool_screen.dart';
import 'privacy_screen.dart';
import 'redact_screen.dart';
import 'scan_screen.dart';
import 'security_screen.dart';
import 'sign_screen.dart';

import '../platform_support.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/grouped_list.dart';
import '../widgets/hero_card.dart';
import '../widgets/page_scaffold.dart';
import '../widgets/trust_footer.dart';

/// The one tool that works without the engines' service.
const securityCheckTitle = 'Security check';

/// Tools tab: the document capabilities PaperWarden is building.
///
/// A tool is "Coming soon" until its engine passes feasibility and its
/// corpus lands (`PRODUCT_INVARIANTS.md` 12). The built ones open their
/// screen, except on iOS, where most cannot run yet (ADR-0010).
class ToolsScreen extends StatelessWidget {
  const ToolsScreen({super.key});

  /// Tools that work, with the screen each opens.
  static final _built = [
    (
      Icons.sync,
      'Convert',
      'PDF to pictures or text, PNG and JPEG',
      (BuildContext context) => const ConvertScreen(),
    ),
    (
      Icons.merge_type,
      'Merge PDFs',
      'Combine PDFs into one',
      (BuildContext context) => const MergeScreen(),
    ),
    (
      Icons.photo_camera_outlined,
      'Scan',
      'Photograph pages into a PDF',
      (BuildContext context) => const ScanScreen(),
    ),
    (
      Icons.collections_outlined,
      'Images to PDF',
      'Put photos and pictures in a PDF',
      (BuildContext context) => const ImagesToPdfScreen(),
    ),
    (
      Icons.reorder,
      'Organize pages',
      'Reorder, repeat or remove pages',
      (BuildContext context) => const OrganizeScreen(),
    ),
    (
      Icons.document_scanner_outlined,
      'Recognize text',
      'Copy the text from a photo or scan',
      (BuildContext context) => const OcrScreen(),
    ),
    (
      Icons.format_strikethrough,
      'Redact',
      'Black out text and pictures for good',
      (BuildContext context) => const RedactScreen(),
    ),
    (
      Icons.edit_note,
      'Fill in form',
      'Type in the fields of a PDF form',
      (BuildContext context) => const FormScreen(),
    ),
    (
      Icons.draw_outlined,
      'Sign',
      'Draw your signature on a PDF',
      (BuildContext context) => const SignScreen(),
    ),
    (
      Icons.privacy_tip_outlined,
      'Privacy',
      'See and remove hidden data',
      (BuildContext context) => const PrivacyScreen(),
    ),
    (
      Icons.security,
      securityCheckTitle,
      'See if a file is what it claims',
      (BuildContext context) => const SecurityScreen(),
    ),
    (
      Icons.dynamic_feed,
      'Batch',
      'Do the same to several PDFs',
      (BuildContext context) => const BatchScreen(),
    ),
    for (final tool in PdfTool.values)
      (
        tool.icon,
        tool.title,
        tool.subtitle,
        (BuildContext context) => PdfToolScreen(tool: tool),
      ),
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
                // The security check is Rust in the app; the others need the
                // engines' service.
                notHere: hasEngineService || title == securityCheckTitle
                    ? null
                    : notOnIphone,
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: screen),
                ),
              ),
          ],
        ),
      ],
    );
  }
}
