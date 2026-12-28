import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../screens/viewer_screen.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/file_type_badge.dart';
import '../widgets/grouped_list.dart';
import 'library.dart';

/// "Today", "Yesterday" or "3 Dec 2026", for [at] seconds since the epoch.
String dayLabel(int at, DateTime now) {
  final day = DateTime.fromMillisecondsSinceEpoch(at * 1000);
  final days = DateTime.utc(now.year, now.month, now.day)
      .difference(DateTime.utc(day.year, day.month, day.day))
      .inDays;
  if (days == 0) return 'Today';
  if (days == 1) return 'Yesterday';
  const months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  return '${day.day} ${months[day.month - 1]} ${day.year}';
}

String _sourceLabel(LibrarySource source) => switch (source) {
      LibrarySource.opened => 'Opened',
      LibrarySource.made => 'Made here',
      LibrarySource.scanned => 'Scanned',
    };

/// Opens a remembered PDF through a private copy, as a picked one is opened.
Future<void> openRemembered(
  BuildContext context,
  WidgetRef ref,
  LibraryDocument document,
) async {
  final library = ref.read(libraryProvider.notifier);
  final result =
      await ref.read(documentPickerProvider).openKept(document.address);
  if (!context.mounted) {
    if (result is PickedPdf) result.release();
    return;
  }
  switch (result) {
    case PickedPdf():
      library.used(document).ignore();
      try {
        await Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) =>
                ViewerScreen(path: result.path, name: document.name),
          ),
        );
      } finally {
        result.release();
      }
    case PickCancelled():
      break;
    case PickFailed(reason: PickFailure.unreadable):
      final remove = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text("This file can't be opened"),
          content: const Text(
            'It may have been moved, renamed or deleted, or PaperWarden may '
            'no longer be allowed to read it. If you still have it, open it '
            'again with "Open a PDF".',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialog).pop(false),
              child: const Text('Keep in list'),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialog).pop(true),
              child: const Text('Remove from list'),
            ),
          ],
        ),
      );
      if (remove ?? false) await library.forget(document);
    case PickFailed(:final reason):
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(pickFailureMessage(reason))),
      );
  }
}

/// Remembered documents, each opening with a tap and with a menu.
class DocumentList extends ConsumerWidget {
  const DocumentList(this.documents, {super.key});

  final List<LibraryDocument> documents;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final now = DateTime.now();
    return GroupedList(
      children: [
        for (final document in documents)
          ListTile(
            key: ValueKey(document.id),
            leading: const ExcludeSemantics(child: FileTypeBadge(FileKind.pdf)),
            title: Text(
              document.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(
              [
                _sourceLabel(document.source),
                dayLabel(document.usedAt, now),
                if (document.folder != null) document.folder!,
              ].join(' · '),
              style: text.bodySmall?.copyWith(color: palette.textSecondary),
            ),
            trailing: IconButton(
              tooltip: 'More for ${document.name}',
              icon: const Icon(Icons.more_vert),
              onPressed: () => _menu(context, ref, document),
            ),
            onTap: () => openRemembered(context, ref, document),
          ),
      ],
    );
  }

  static Future<void> _menu(
    BuildContext context,
    WidgetRef ref,
    LibraryDocument document,
  ) async {
    final library = ref.read(libraryProvider.notifier);
    final action = await showModalBottomSheet<Future<void> Function()>(
      context: context,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.drive_file_move_outline),
              title: const Text('Move to folder'),
              onTap: () => Navigator.of(sheet)
                  .pop(() => _chooseFolder(context, ref, document)),
            ),
            if (document.folder != null)
              ListTile(
                leading: const Icon(Icons.folder_off_outlined),
                title: Text('Take out of ${document.folder}'),
                onTap: () =>
                    Navigator.of(sheet).pop(() => library.move(document, null)),
              ),
            ListTile(
              leading: const Icon(Icons.playlist_remove),
              title: const Text('Remove from list'),
              subtitle: const Text('The file itself is not deleted.'),
              onTap: () =>
                  Navigator.of(sheet).pop(() => library.forget(document)),
            ),
          ],
        ),
      ),
    );
    await action?.call();
  }

  static Future<void> _chooseFolder(
    BuildContext context,
    WidgetRef ref,
    LibraryDocument document,
  ) async {
    if (!context.mounted) return;
    final folders = ref.read(libraryProvider).value?.folders.keys ?? const [];
    final folder = await showDialog<String>(
      context: context,
      builder: (_) => _FolderDialog(
        [
          for (final name in folders)
            if (name != document.folder) name,
        ],
      ),
    );
    if (folder == null) return;
    try {
      await ref.read(libraryProvider.notifier).move(document, folder);
    } on Object {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text("Couldn't move it. Folders hold up to 80 files."),
        ),
      );
    }
  }
}

/// Picks a folder that exists, or names a new one.
class _FolderDialog extends StatefulWidget {
  const _FolderDialog(this.folders);

  final List<String> folders;

  @override
  State<_FolderDialog> createState() => _FolderDialogState();
}

class _FolderDialogState extends State<_FolderDialog> {
  final _name = TextEditingController();

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _done([String? _]) {
    final name = _name.text.trim();
    if (name.isNotEmpty) Navigator.of(context).pop(name);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('Move to folder'),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final folder in widget.folders)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.folder_outlined),
                title: Text(folder),
                onTap: () => Navigator.of(context).pop(folder),
              ),
            if (widget.folders.isNotEmpty) const SizedBox(height: Space.md),
            TextField(
              controller: _name,
              maxLength: 40,
              textInputAction: TextInputAction.done,
              onSubmitted: _done,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(labelText: 'New folder'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: _name.text.trim().isEmpty ? null : _done,
            child: const Text('Move'),
          ),
        ],
      );
}

/// Everything in one folder.
class FolderScreen extends ConsumerWidget {
  const FolderScreen(this.folder, {super.key});

  final String folder;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final documents = <LibraryDocument>[
      for (final document in ref.watch(libraryProvider).value?.documents ??
          const <LibraryDocument>[])
        if (document.folder == folder) document,
    ];
    return Scaffold(
      backgroundColor: context.palette.background,
      appBar: AppBar(title: Text(folder)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(Space.lg),
          children: [
            if (documents.isEmpty)
              const Text('This folder is empty, so it is gone from the list.')
            else
              DocumentList(documents),
          ],
        ),
      ),
    );
  }
}
