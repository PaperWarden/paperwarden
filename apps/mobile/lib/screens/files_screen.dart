import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../library/document_list.dart';
import '../library/library.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/empty_state.dart';
import '../widgets/grouped_list.dart';
import '../widgets/page_scaffold.dart';
import '../widgets/section_heading.dart';
import '../widgets/trust_footer.dart';
import 'viewer_screen.dart';

/// The filters offered above the file list. PaperWarden opens PDFs only, so
/// they tell where a PDF came from.
enum FileFilter {
  all('All', null),
  opened('Opened', LibrarySource.opened),
  made('Made here', LibrarySource.made),
  scans('Scans', LibrarySource.scanned);

  const FileFilter(this.label, this.source);

  final String label;
  final LibrarySource? source;
}

/// Files tab: open a PDF, and find the ones opened or made before.
///
/// "Open a PDF" picks a file with the system picker and shows it (#90); the
/// private copy is removed when the viewer closes. The list holds
/// references, never copies (ADR-0009), and is off until it is turned on in
/// Settings.
class FilesScreen extends ConsumerStatefulWidget {
  const FilesScreen({super.key});

  @override
  ConsumerState<FilesScreen> createState() => _FilesScreenState();
}

class _FilesScreenState extends ConsumerState<FilesScreen> {
  FileFilter _filter = FileFilter.all;
  var _query = '';
  var _opening = false;

  Future<void> _openPdf() async {
    setState(() => _opening = true);
    try {
      await openPickedPdf(context, ref);
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final library = ref.watch(libraryProvider).value ?? const LibraryState();
    final words = _query.toLowerCase().split(RegExp(r'\s+'))
      ..removeWhere((word) => word.isEmpty);
    final searching = words.isNotEmpty;
    final shown = [
      for (final document in library.documents)
        if ((_filter.source == null || document.source == _filter.source) &&
            words.every('${document.name} ${document.folder ?? ''}'
                .toLowerCase()
                .contains))
          document,
    ];
    final folders = library.folders;
    return PageScaffold(
      title: 'Files',
      footer: const TrustFooter('Stored on this device'),
      children: [
        FilledButton.icon(
          onPressed: _opening ? null : _openPdf,
          icon: const Icon(Icons.file_open_outlined),
          label: const Text('Open a PDF'),
        ),
        const SizedBox(height: Space.lg),
        TextField(
          textInputAction: TextInputAction.search,
          onChanged: (value) => setState(() => _query = value),
          decoration: InputDecoration(
            hintText: 'Search files',
            prefixIcon: const Icon(Icons.search),
            filled: true,
            fillColor: palette.surface,
            contentPadding: const EdgeInsets.symmetric(vertical: Space.md),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(Radii.control),
              borderSide: BorderSide(color: palette.outline),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(Radii.control),
              borderSide: BorderSide(color: palette.outline),
            ),
          ),
        ),
        const SizedBox(height: Space.md),
        Wrap(
          spacing: Space.sm,
          runSpacing: Space.sm,
          children: [
            for (final filter in FileFilter.values)
              _FilterChip(
                filter: filter,
                selected: filter == _filter,
                onSelected: () => setState(() => _filter = filter),
              ),
          ],
        ),
        if (!searching) ...[
          const SectionHeading('Folders'),
          if (folders.isEmpty)
            const EmptyState(
              icon: Icons.folder_outlined,
              title: 'No folders yet',
              message: 'Use the menu next to a file to put it in a folder.',
            )
          else
            GroupedList(
              children: [
                for (final MapEntry(key: name, value: count) in folders.entries)
                  ListRow(
                    leading: Icon(Icons.folder_outlined, color: palette.accent),
                    title: name,
                    value: '$count',
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => FolderScreen(name),
                      ),
                    ),
                  ),
              ],
            ),
        ],
        SectionHeading(searching ? 'Results' : 'Recent files'),
        if (shown.isNotEmpty)
          DocumentList(shown)
        else if (library.documents.isNotEmpty)
          const EmptyState(
            icon: Icons.search_off,
            title: 'No matching files',
            message: 'Try another word or filter.',
          )
        else
          EmptyState(
            icon: Icons.description_outlined,
            title: 'No files yet',
            message: emptyLibraryMessage(library),
          ),
      ],
    );
  }
}

/// What an empty list says: how to fill it, or that it is turned off.
String emptyLibraryMessage(LibraryState library) => library.enabled
    ? 'PDFs you open or make in PaperWarden appear here. They stay where '
        'they are on this device.'
    : 'PaperWarden is not remembering files. You can turn that on in '
        'Settings.';

class _FilterChip extends StatelessWidget {
  const _FilterChip({
    required this.filter,
    required this.selected,
    required this.onSelected,
  });

  final FileFilter filter;
  final bool selected;
  final VoidCallback onSelected;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return ChoiceChip(
      label: Text(filter.label),
      selected: selected,
      onSelected: (_) => onSelected(),
      showCheckmark: false,
      selectedColor: palette.brandFill,
      backgroundColor: palette.surface,
      side: BorderSide(color: selected ? palette.brandFill : palette.outline),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(Radii.control),
      ),
      labelStyle: Theme.of(context).textTheme.labelLarge?.copyWith(
            color: selected ? palette.onBrand : palette.text,
          ),
    );
  }
}
