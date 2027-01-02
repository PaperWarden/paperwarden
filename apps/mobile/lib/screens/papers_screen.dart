import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../library/document_list.dart';
import '../library/library.dart';
import '../library/paper_pictures.dart';
import '../platform_support.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/jacket.dart';
import '../widgets/paper.dart';
import '../widgets/screens.dart';
import '../widgets/shapes.dart';
import '../widgets/tool_layouts.dart' show formatSize;
import 'all_papers_screen.dart';
import 'settings_screen.dart';
import 'viewer_screen.dart';

/// Papers under the one used last, before "See all".
const recentPapers = 3;

/// Opens the settings, from the gear on the app's two standing places.
class SettingsButton extends StatelessWidget {
  const SettingsButton({super.key});

  @override
  Widget build(BuildContext context) => IconButton(
        tooltip: 'Settings',
        icon: const Icon(Icons.settings_outlined),
        onPressed: () => Navigator.of(context).push(
          MaterialPageRoute<void>(builder: (_) => const SettingsScreen()),
        ),
      );
}

/// Papers: the one used last, standing on the desk, then the ones before it.
///
/// The list holds references, never copies (ADR-0009), and is off until the
/// user turns it on, here or in Settings.
class PapersScreen extends ConsumerStatefulWidget {
  const PapersScreen({super.key});

  @override
  ConsumerState<PapersScreen> createState() => _PapersScreenState();
}

class _PapersScreenState extends ConsumerState<PapersScreen> {
  var _opening = false;

  Future<void> _openPdf() async {
    if (_opening) return;
    setState(() => _opening = true);
    try {
      await openPickedPdf(context, ref);
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  void _seeAll({bool search = false}) => Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => AllPapersScreen(search: search),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final loaded = ref.watch(libraryProvider);
    final library = loaded.value ?? const LibraryState();
    final documents = library.documents;
    return DeskScreen(
      title: 'PaperWarden',
      leading: Leading.none,
      actions: [
        if (documents.isNotEmpty)
          IconButton(
            tooltip: 'Search papers',
            icon: const Icon(Icons.search),
            onPressed: () => _seeAll(search: true),
          ),
        const SettingsButton(),
      ],
      child: documents.isNotEmpty
          ? _papers(context, documents)
          : loaded.isLoading
              ? const SizedBox.shrink()
              : _empty(context, library),
    );
  }

  Widget _empty(BuildContext context, LibraryState library) {
    final palette = context.palette;
    final canRemember = canListPapers &&
        !library.enabled &&
        ref.watch(libraryBackendProvider) != null;
    return LayoutBuilder(
      builder: (context, box) => SingleChildScrollView(
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: box.maxHeight),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  Space.xl,
                  Space.lg,
                  Space.xl,
                  Space.xxl,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Semantics(
                      header: true,
                      child: Text(
                        'No papers yet',
                        style: Theme.of(context)
                            .textTheme
                            .headlineLarge
                            ?.copyWith(color: palette.onField),
                      ),
                    ),
                    const SizedBox(height: Space.xs),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 320),
                      child: Text(
                        hasEngineService
                            ? 'Open a PDF or scan a page. Everything stays '
                                'on this phone.'
                            : 'Open a PDF. Scan is not on iPhone yet. '
                                'Everything stays on this phone.',
                      ),
                    ),
                    const SizedBox(height: Space.xl),
                    Wrap(
                      spacing: Space.xl,
                      runSpacing: Space.xs,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        ConstrainedBox(
                          constraints: const BoxConstraints(minWidth: 160),
                          child: FilledButton(
                            onPressed: _opening ? null : _openPdf,
                            child: const Text('Open a PDF'),
                          ),
                        ),
                        if (canRemember)
                          LinkButton(
                            'List what I open',
                            onPressed: _remember,
                            alignment: Alignment.centerLeft,
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: Space.sm),
              ClipRect(
                child: SizedBox(
                  // Down behind the jacket, and never the reason to scroll.
                  height: (box.maxHeight - 206).clamp(120, 1000),
                  child: const OverflowBox(
                    alignment: Alignment.topCenter,
                    maxHeight: double.infinity,
                    child: ExcludeSemantics(
                      child: Center(
                        heightFactor: 1,
                        child: CustomPaint(
                          size: Size(264, 377),
                          painter: BlankPagePainter(),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _remember() async {
    await ref.read(libraryProvider.notifier).setEnabled(true);
    if (!mounted) return;
    say(context, 'PDFs you open or make will be listed here');
  }

  Widget _papers(BuildContext context, List<LibraryDocument> documents) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final recent = documents.skip(1).take(recentPapers).toList();
    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(child: _Hero(documents.first)),
        SliverFillRemaining(
          hasScrollBody: false,
          child: Material(
            color: palette.background,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                Space.xl,
                Space.lg,
                Space.xl,
                Space.lg + MediaQuery.paddingOf(context).bottom,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: Semantics(
                            header: true,
                            child: Text('All papers', style: text.titleLarge),
                          ),
                        ),
                      ),
                      LinkButton('See all', onPressed: _seeAll),
                    ],
                  ),
                  const ThickRule(),
                  for (final document in recent)
                    DocumentRow(
                      document,
                      key: ValueKey(document.id),
                      brief: true,
                    ),
                  PaperRow(
                    title: recent.isEmpty ? 'Open a PDF' : 'Open another PDF',
                    strong: false,
                    link: 'Choose',
                    onTap: _openPdf,
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Under the name of a paper that is no longer where it was.
const unreadablePaper = "Can't be read now";

/// Said of a paper that only opens with its password.
const lockedPaper = 'Has a password';

/// The paper used last, standing on the desk.
class _Hero extends ConsumerWidget {
  const _Hero(this.document);

  final LibraryDocument document;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final screen = MediaQuery.sizeOf(context).width;
    final large = largeText(context);
    final guarded = document.source == LibrarySource.guarded;
    final width = screen < 340 ? 144.0 : 164.0;
    final height = large ? 120.0 : (screen < 340 ? 212.0 : 232.0);
    return PaperPictureOf(
      document,
      width: width,
      builder: (context, picture, image) {
        final pages = picture?.pages;
        // Two lines from the start: what is under them must not jump when
        // the file has been read.
        final facts = switch (picture) {
          null => const ['', ''],
          PaperPicture(size: null) => const [unreadablePaper],
          PaperPicture(locked: true, :final size?) => [
              lockedPaper,
              formatSize(size),
            ],
          PaperPicture(:final size?) => [
              switch (pages) {
                null => '',
                1 => '1 page',
                _ => '$pages pages',
              },
              formatSize(size),
            ],
        };
        final page = GestureDetector(
          onTap: () => openRemembered(context, ref, document),
          excludeFromSemantics: true,
          child: ClipRect(
            child: SizedBox(
              width: width,
              height: height,
              child: OverflowBox(
                alignment: Alignment.topCenter,
                maxHeight: double.infinity,
                child: DressedPage(
                  width: width,
                  aspectRatio:
                      guarded ? DressedPage.pageAspect : aspectOfImage(image),
                  jacket: guarded,
                  child: guarded || image == null
                      ? null
                      : RawImage(image: image, fit: BoxFit.fill),
                ),
              ),
            ),
          ),
        );
        final words = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Semantics(
              header: true,
              child: Text(
                paperName(document.name),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: text.titleLarge?.copyWith(color: palette.onField),
              ),
            ),
            for (final fact in facts)
              Padding(
                padding: const EdgeInsets.only(top: Space.xs),
                child: Text(
                  fact,
                  style: text.bodySmall?.copyWith(color: palette.onField),
                ),
              ),
            const SizedBox(height: Space.xs),
            Row(
              children: [
                if (guarded) ...[
                  const GuardBadge(),
                  const SizedBox(width: 6),
                ],
                Flexible(
                  child: Text(
                    guarded ? 'On guard' : 'Not on guard',
                    style: text.labelLarge?.copyWith(color: palette.onField),
                  ),
                ),
              ],
            ),
          ],
        );
        final buttons = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            FilledButton(
              onPressed: () => openRemembered(context, ref, document),
              child: const Text('Open'),
            ),
            if (guarded)
              LinkButton(
                'What was done',
                onPressed: () => _whatWasDone(context, picture),
                alignment: Alignment.center,
              )
            else if (hasEngineService)
              LinkButton(
                'Put on guard',
                onPressed: () => guardRemembered(context, ref, document),
                alignment: Alignment.center,
              ),
          ],
        );
        return Padding(
          padding: const EdgeInsets.fromLTRB(Space.xl, Space.sm, Space.xl, 0),
          child: large
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    words,
                    const SizedBox(height: Space.md),
                    buttons,
                    const SizedBox(height: Space.md),
                    Align(alignment: Alignment.centerLeft, child: page),
                  ],
                )
              // As high as the page, or more for a long name.
              : IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Align(alignment: Alignment.bottomLeft, child: page),
                      const SizedBox(width: Space.xl),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            words,
                            const SizedBox(height: Space.md),
                            const Spacer(),
                            buttons,
                            const SizedBox(height: Space.sm),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
        );
      },
    );
  }

  Future<void> _whatWasDone(BuildContext context, PaperPicture? picture) =>
      showPaperSheet<void>(
        context,
        title: paperName(document.name),
        children: (_) => [
          ...protectionFacts((
            blackedOut: document.blackedOut,
            cleaned: document.cleaned,
            locked: document.locked,
          )),
        ],
      );
}

/// What was done to a copy on guard, line by line.
List<Widget> protectionFacts(Protection done) => [
      FactRow('Blacked out', placesLabel(done.blackedOut)),
      FactRow('Hidden details', done.cleaned ? 'Removed' : 'Kept'),
      FactRow('Password', done.locked ? 'On' : 'Off'),
      const FactRow('Your original', 'Not changed'),
    ];

/// "Nothing", "1 place", "2 places".
String placesLabel(int places) => switch (places) {
      0 => 'Nothing',
      1 => '1 place',
      _ => '$places places',
    };
