import 'package:flutter/material.dart';

import '../platform_support.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/paper.dart';
import '../widgets/screens.dart';
import '../widgets/tool_drawing.dart';
import 'all_papers_screen.dart';
import 'batch_screen.dart';
import 'convert_screen.dart';
import 'form_screen.dart';
import 'images_to_pdf_screen.dart';
import 'merge_screen.dart';
import 'ocr_screen.dart';
import 'organize_screen.dart';
import 'papers_screen.dart' show SettingsButton;
import 'pdf_tool_screen.dart';
import 'privacy_screen.dart';
import 'redact_screen.dart';
import 'scan_screen.dart';
import 'security_screen.dart';
import 'sign_screen.dart';

/// The one tool that works without the engines' service.
const securityCheckTitle = 'Security check';

/// Shown over the tools where only that one works.
const mostNotOnIphone =
    'On iPhone, only Security check works for now. The others are not there '
    'yet.';

typedef _Tool = (String, ToolDrawing, Widget Function());

/// Every tool there is. Only built ones are listed (`PRODUCT_INVARIANTS.md`
/// 12), and where a platform can't run one yet (ADR-0010), it says so.
final _groups = <(String, List<_Tool>)>[
  (
    'Protect',
    [
      ('Black out', ToolDrawing.blackOut, () => const RedactScreen()),
      (
        'Hidden details',
        ToolDrawing.hiddenDetails,
        () => const PrivacyScreen()
      ),
      (
        'Password',
        ToolDrawing.password,
        () => const PdfToolScreen(tool: PdfTool.protect),
      ),
      (
        securityCheckTitle,
        ToolDrawing.securityCheck,
        () => const SecurityScreen(),
      ),
    ],
  ),
  (
    'Bring in',
    [
      ('Scan', ToolDrawing.scan, () => const ScanScreen()),
      (
        'Images to PDF',
        ToolDrawing.imagesToPdf,
        () => const ImagesToPdfScreen()
      ),
      ('Convert', ToolDrawing.convert, () => const ConvertScreen()),
      ('Read text', ToolDrawing.readText, () => const OcrScreen()),
    ],
  ),
  (
    'Pages',
    [
      ('Organize', ToolDrawing.organize, () => const OrganizeScreen()),
      ('Merge', ToolDrawing.merge, () => const MergeScreen()),
      (
        'Extract',
        ToolDrawing.extract,
        () => const PdfToolScreen(tool: PdfTool.extract),
      ),
      (
        'Rotate',
        ToolDrawing.rotate,
        () => const PdfToolScreen(tool: PdfTool.rotate),
      ),
    ],
  ),
  (
    'Finish',
    [
      ('Fill in form', ToolDrawing.fillInForm, () => const FormScreen()),
      ('Sign', ToolDrawing.sign, () => const SignScreen()),
      (
        'Compress',
        ToolDrawing.compress,
        () => const PdfToolScreen(tool: PdfTool.compress),
      ),
      (
        'Repair',
        ToolDrawing.repair,
        () => const PdfToolScreen(tool: PdfTool.repair),
      ),
    ],
  ),
];

/// Tools: everything that can be done to a paper, in four groups.
class ToolsScreen extends StatelessWidget {
  const ToolsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    void open(Widget Function() screen) => Navigator.of(context).push(
          MaterialPageRoute<void>(builder: (_) => screen()),
        );
    return DeskScreen(
      title: 'Tools',
      leading: Leading.none,
      actions: [
        if (canListPapers)
          IconButton(
            tooltip: 'Search papers',
            icon: const Icon(Icons.search),
            onPressed: () => open(() => const AllPapersScreen(search: true)),
          ),
        const SettingsButton(),
      ],
      child: Material(
        color: palette.background,
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            Space.xl,
            Space.md,
            Space.xl,
            Space.lg + MediaQuery.paddingOf(context).bottom,
          ),
          children: [
            if (!hasEngineService)
              const Padding(
                padding: EdgeInsets.only(bottom: Space.lg),
                child: Hint(mostNotOnIphone, top: 0),
              ),
            for (final (index, (label, tools)) in _groups.indexed) ...[
              if (index > 0) const SizedBox(height: Space.xs),
              SectionLabel(label, first: true),
              const SizedBox(height: Space.xs),
              _Grid(tools, onOpen: open),
            ],
            const SizedBox(height: 6),
            DecoratedBox(
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: palette.line)),
              ),
              child: PaperRow(
                title: 'Several PDFs at once',
                link: hasEngineService ? 'Choose' : null,
                off: hasEngineService ? null : notOnIphone,
                onTap: () => open(() => const BatchScreen()),
                line: false,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Grid extends StatelessWidget {
  const _Grid(this.tools, {required this.onOpen});

  final List<_Tool> tools;
  final void Function(Widget Function() screen) onOpen;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, box) {
          final columns = largeText(context)
              ? 1
              : box.maxWidth >= 640
                  ? 4
                  : 2;
          return Column(
            children: [
              for (var row = 0; row < tools.length; row += columns)
                Row(
                  spacing: Space.sm,
                  children: [
                    for (var i = row; i < row + columns; i++)
                      Expanded(
                        // The second of two has the longer names.
                        flex: columns == 2 && i.isOdd ? 164 : 148,
                        child: _Cell(tools[i], onOpen: onOpen),
                      ),
                  ],
                ),
            ],
          );
        },
      );
}

class _Cell extends StatelessWidget {
  const _Cell(this.tool, {required this.onOpen});

  final _Tool tool;
  final void Function(Widget Function() screen) onOpen;

  @override
  Widget build(BuildContext context) {
    final (label, drawing, screen) = tool;
    final on = hasEngineService || label == securityCheckTitle;
    final palette = context.palette;
    return MergeSemantics(
      child: Semantics(
        button: true,
        enabled: on,
        hint: on ? null : notOnIphone,
        child: InkWell(
          onTap: on ? () => onOpen(screen) : null,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 50),
            child: Row(
              children: [
                Opacity(opacity: on ? 1 : 0.4, child: drawing.picture()),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    label,
                    style: Theme.of(context)
                        .textTheme
                        .titleMedium
                        ?.copyWith(color: on ? null : palette.textSecondary),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
