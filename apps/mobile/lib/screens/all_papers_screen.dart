import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../library/document_list.dart';
import '../library/library.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/paper.dart';
import '../widgets/screens.dart';

/// The folder tabs over the list.
enum PaperTab {
  all('All'),
  guarded('On guard'),
  scans('Scans'),
  folders('Folders');

  const PaperTab(this.label);

  final String label;
}

/// Every remembered paper, under folder tabs, with a search of names and
/// folders.
class AllPapersScreen extends ConsumerStatefulWidget {
  const AllPapersScreen({super.key, this.search = false});

  /// Whether to start in the search field.
  final bool search;

  @override
  ConsumerState<AllPapersScreen> createState() => _AllPapersScreenState();
}

class _AllPapersScreenState extends ConsumerState<AllPapersScreen> {
  final _search = TextEditingController();
  var _tab = PaperTab.all;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _clear() => setState(_search.clear);

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final library = ref.watch(libraryProvider).value ?? const LibraryState();
    final typed = _search.text.trim();
    final words = typed.toLowerCase().split(RegExp(r'\s+'))
      ..removeWhere((word) => word.isEmpty);
    bool matches(String text) => words.every(text.toLowerCase().contains);
    final shown = [
      for (final document in library.documents)
        if (switch (_tab) {
              PaperTab.all || PaperTab.folders => true,
              PaperTab.guarded => document.source == LibrarySource.guarded,
              PaperTab.scans => document.source == LibrarySource.scanned,
            } &&
            matches('${paperName(document.name)} ${document.folder ?? ''}'))
          document,
    ];
    final folders = [
      for (final folder in library.folders.entries)
        if (matches(folder.key)) folder,
    ];
    final onFolders = _tab == PaperTab.folders;
    final empty = onFolders ? folders.isEmpty : shown.isEmpty;
    return DeskScreen(
      title: 'All papers',
      actions: [
        if (library.documents.isNotEmpty)
          IconButton(
            tooltip: 'New folder',
            icon: const Icon(Icons.create_new_folder_outlined),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const NewFolderScreen()),
            ),
          ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: Space.xl),
            child: TextField(
              controller: _search,
              autofocus: widget.search,
              textInputAction: TextInputAction.search,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                constraints: const BoxConstraints(minHeight: tapTarget),
                hintText: 'Search papers',
                filled: true,
                fillColor: palette.background,
                prefixIcon: Icon(Icons.search, size: 24, color: palette.text),
                suffixIcon: _search.text.isEmpty
                    ? null
                    : IconButton(
                        tooltip: 'Clear search',
                        icon: Icon(Icons.close, size: 24, color: palette.text),
                        onPressed: _clear,
                      ),
                enabledBorder: const OutlineInputBorder(
                  borderRadius: BorderRadius.zero,
                  borderSide: BorderSide.none,
                ),
                contentPadding: const EdgeInsets.symmetric(vertical: Space.md),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              Space.xl,
              Space.md,
              Space.xl,
              0,
            ),
            child: FolderTabs<PaperTab>(
              values: PaperTab.values,
              label: (tab) => tab.label,
              chosen: _tab,
              onChosen: (tab) => setState(() => _tab = tab),
            ),
          ),
          Expanded(
            child: Material(
              color: palette.background,
              child: empty
                  ? _nothing(context, library, typed)
                  : ListView.builder(
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      padding: EdgeInsets.fromLTRB(
                        Space.xl,
                        Space.sm,
                        Space.xl,
                        Space.xl + MediaQuery.viewPaddingOf(context).bottom,
                      ),
                      itemCount: onFolders ? folders.length : shown.length,
                      itemBuilder: (context, index) => onFolders
                          ? PaperRow(
                              title: folders[index].key,
                              value: folders[index].value == 1
                                  ? '1 paper'
                                  : '${folders[index].value} papers',
                              onTap: () => Navigator.of(context).push(
                                MaterialPageRoute<void>(
                                  builder: (_) =>
                                      FolderScreen(folders[index].key),
                                ),
                              ),
                            )
                          : DocumentRow(
                              shown[index],
                              key: ValueKey(shown[index].id),
                            ),
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _nothing(BuildContext context, LibraryState library, String typed) {
    final text = Theme.of(context).textTheme;
    final count = library.documents.length;
    final (title, message) = typed.isNotEmpty
        ? (
            _tab == PaperTab.folders
                ? 'No folder is called “$typed”'
                : 'No paper is called “$typed”',
            _tab == PaperTab.all
                ? 'Check the spelling, or look through '
                    '${count == 1 ? 'the one paper' : 'all $count papers'}.'
                : 'Check the spelling, or look under All.',
          )
        : switch (_tab) {
            PaperTab.all => ('No papers yet', emptyLibraryMessage(library)),
            PaperTab.guarded => (
                'Nothing on guard',
                'Open a paper and choose Put on guard. The protected copy you '
                    'save is listed here.',
              ),
            PaperTab.scans => (
                'No scans yet',
                'Pages you scan and save are listed here.',
              ),
            PaperTab.folders => (
                'No folders yet',
                'Use the dots next to a paper to move it to a folder.',
              ),
          };
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        Space.xl,
        Space.xxxl,
        Space.xl,
        Space.xl,
      ),
      children: [
        Semantics(
          header: true,
          liveRegion: true,
          child: Text(title, style: text.headlineLarge),
        ),
        const SizedBox(height: Space.sm),
        Text(message),
        if (typed.isNotEmpty) ...[
          const SizedBox(height: Space.xl),
          Align(
            alignment: Alignment.centerLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 160),
              child: OutlinedButton(
                onPressed: _clear,
                child: const Text('Clear search'),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// What an empty list says: how to fill it, or that it is turned off.
String emptyLibraryMessage(LibraryState library) => library.enabled
    ? 'PDFs you open or make in PaperWarden are listed here. They stay where '
        'they are on this phone.'
    : 'PaperWarden is not remembering files. You can turn that on in '
        'Settings.';
