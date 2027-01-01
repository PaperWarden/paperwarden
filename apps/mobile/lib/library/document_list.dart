import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../platform_support.dart';
import '../screens/guard_screen.dart';
import '../screens/viewer_screen.dart';
import '../widgets/jacket.dart';
import '../theme/palette.dart';
import '../widgets/paper.dart';
import '../widgets/screens.dart';
import 'library.dart';
import 'paper_pictures.dart';

/// "Today", "Yesterday", "3 Dec", or "3 Dec 2026" in another year, for [at]
/// seconds since the epoch.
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
  final date = '${day.day} ${months[day.month - 1]}';
  return day.year == now.year ? date : '$date ${day.year}';
}

/// Where a paper came from, in a word or two.
String sourceLabel(LibrarySource source) => switch (source) {
      LibrarySource.opened => 'Opened',
      LibrarySource.made => 'Made here',
      LibrarySource.scanned => 'Scanned',
      LibrarySource.guarded => 'On guard',
    };

/// Opens a private copy of the remembered [document] for [screen], and
/// deletes the copy when that closes. Says so if the file can't be read.
Future<void> withRemembered(
  BuildContext context,
  WidgetRef ref,
  LibraryDocument document,
  Widget Function(PickedPdf copy) screen,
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
          MaterialPageRoute<void>(builder: (_) => screen(result)),
        );
      } finally {
        result.release();
      }
    case PickCancelled():
      break;
    case PickFailed(reason: PickFailure.unreadable):
      await Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => MissingPaperScreen(document)),
      );
    case PickFailed(:final reason):
      say(context, pickFailureMessage(reason));
  }
}

/// Opens a remembered PDF through a private copy, as a picked one is opened.
Future<void> openRemembered(
  BuildContext context,
  WidgetRef ref,
  LibraryDocument document,
) =>
    withRemembered(
      context,
      ref,
      document,
      (copy) => ViewerScreen(
        path: copy.path,
        name: document.name,
        size: copy.size,
        document: document,
        guard: document.source != LibrarySource.guarded,
      ),
    );

/// Opens a remembered PDF to put it on guard.
Future<void> guardRemembered(
  BuildContext context,
  WidgetRef ref,
  LibraryDocument document,
) =>
    withRemembered(
      context,
      ref,
      document,
      (copy) => GuardScreen(path: copy.path, name: document.name),
    );

/// The file behind a list entry is gone, or may not be read any more.
class MissingPaperScreen extends ConsumerWidget {
  const MissingPaperScreen(this.document, {super.key});

  final LibraryDocument document;

  @override
  Widget build(BuildContext context, WidgetRef ref) => SheetScreen(
        title: "This file can't be opened",
        jacket: JacketBar(
          JacketAction('Find the file', () async {
            if (!await openPickedPdf(context, ref) || !context.mounted) return;
            // The one that was found is in the list now: under the old entry
            // if it is the same file, which then was used just now.
            final entry = ref
                .read(libraryProvider)
                .value
                ?.documents
                .where((one) => one.id == document.id)
                .firstOrNull;
            if (entry != null && entry.usedAt == document.usedAt) {
              await ref.read(libraryProvider.notifier).forget(document);
            }
            if (context.mounted) Navigator.of(context).pop();
          }),
        ),
        children: [
          const Text(
            'It may have been moved, renamed or deleted, or PaperWarden may '
            'no longer be allowed to read it. If you still have it, find it '
            'again on your phone.',
          ),
          const SizedBox(height: 20),
          const ThickRule(),
          FactRow('Name', paperName(document.name)),
          FactRow('Last opened', dayLabel(document.usedAt, DateTime.now())),
          LinkButton(
            'Remove from list',
            onPressed: () async {
              await ref.read(libraryProvider.notifier).forget(document);
              if (context.mounted) Navigator.of(context).pop();
            },
            alignment: Alignment.centerLeft,
          ),
        ],
      );
}

/// A remembered document: its first page, name and menu. A tap opens it.
///
/// A paper on guard shows a cover in the jacket, never what is in it.
class DocumentRow extends ConsumerWidget {
  const DocumentRow(this.document, {super.key, this.brief = false});

  final LibraryDocument document;

  /// Whether to say only when it was used, and whether it is on guard.
  final bool brief;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final guarded = document.source == LibrarySource.guarded;
    final name = paperName(document.name);
    return PaperRow(
      page: true,
      maxLines: 2,
      leading: guarded
          ? const PageSlot(jacket: true)
          : PaperPictureOf(
              document,
              width: PageSlot.width,
              builder: (context, _, image) => PageSlot(
                aspectRatio: aspectOfImage(image),
                child: image == null
                    ? null
                    : RawImage(image: image, fit: BoxFit.fill),
              ),
            ),
      title: name,
      note: [
        dayLabel(document.usedAt, DateTime.now()),
        if (!brief || guarded) sourceLabel(document.source),
        if (!brief && document.folder != null) document.folder!,
      ].join(' · '),
      onTap: () => openRemembered(context, ref, document),
      trailing: [
        IconButton(
          tooltip: 'More for $name',
          icon: const Icon(Icons.more_vert),
          color: context.palette.textSecondary,
          onPressed: () => showPaperMenu(context, ref, document),
        ),
      ],
    );
  }
}

/// What can be done with a remembered document, besides opening it.
Future<void> showPaperMenu(
  BuildContext context,
  WidgetRef ref,
  LibraryDocument document,
) async {
  final action = await showPaperSheet<Future<void> Function()>(
    context,
    title: paperName(document.name),
    children: (sheet) => [
      if (document.source != LibrarySource.guarded && hasEngineService)
        PaperRow(
          title: 'Put on guard',
          onTap: () => Navigator.of(sheet)
              .pop(() => guardRemembered(context, ref, document)),
        ),
      ...paperListRows(sheet, context, ref, document),
    ],
  );
  await action?.call();
}

/// The rows that change [document]'s place in the list, for a [sheet] that
/// returns what to do next.
List<Widget> paperListRows(
  BuildContext sheet,
  BuildContext context,
  WidgetRef ref,
  LibraryDocument document, {
  VoidCallback? onRemoved,
}) {
  final library = ref.read(libraryProvider.notifier);
  return [
    PaperRow(
      title: 'Move to folder',
      onTap: () =>
          Navigator.of(sheet).pop(() => _chooseFolder(context, ref, document)),
    ),
    if (document.folder != null)
      PaperRow(
        title: 'Take out of ${document.folder}',
        onTap: () =>
            Navigator.of(sheet).pop(() => library.move(document, null)),
      ),
    PaperRow(
      title: 'Remove from list',
      note: 'The file itself is not deleted',
      line: false,
      onTap: () => Navigator.of(sheet).pop(() async {
        await library.forget(document);
        onRemoved?.call();
      }),
    ),
  ];
}

const _foldersFull = "Couldn't move it. Folders hold up to 80 files.";

Future<void> _chooseFolder(
  BuildContext context,
  WidgetRef ref,
  LibraryDocument document,
) async {
  if (!context.mounted) return;
  final library = ref.read(libraryProvider).value;
  // The document as it is now: it may have been moved since.
  final now = library?.documents.where((one) => one.id == document.id);
  final current = (now?.firstOrNull ?? document).folder;
  final name = ValueNotifier('');
  final folder = await showPaperSheet<String>(
    context,
    title: 'Move to folder',
    children: (sheet) => [
      for (final folder in library?.folders.keys ?? const <String>[])
        if (folder != current)
          PaperRow(
            title: folder,
            onTap: () => Navigator.of(sheet).pop(folder),
          ),
      const SizedBox(height: 16),
      _FolderName(
        name,
        onDone: () {
          if (name.value.isNotEmpty) Navigator.of(sheet).pop(name.value);
        },
      ),
    ],
    jacket: (sheet) => ValueListenableBuilder(
      valueListenable: name,
      builder: (context, value, _) => JacketBar(
        JacketAction(
          'Move',
          value.isEmpty ? null : () => Navigator.of(sheet).pop(value),
        ),
      ),
    ),
  );
  if (folder == null) return;
  try {
    await ref.read(libraryProvider.notifier).move(document, folder);
  } on Object {
    if (context.mounted) say(context, _foldersFull);
  }
}

/// The name of a new folder.
class _FolderName extends StatelessWidget {
  const _FolderName(this.name, {required this.onDone});

  final ValueNotifier<String> name;
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context) => TextField(
        maxLength: 40,
        textInputAction: TextInputAction.done,
        textCapitalization: TextCapitalization.sentences,
        onChanged: (value) => name.value = value.trim(),
        onSubmitted: (_) => onDone(),
        decoration:
            const InputDecoration(labelText: 'New folder', counterText: ''),
      );
}

/// Names a folder and puts papers in it: a folder exists while something is
/// in it.
class NewFolderScreen extends ConsumerStatefulWidget {
  const NewFolderScreen({super.key});

  @override
  ConsumerState<NewFolderScreen> createState() => _NewFolderScreenState();
}

class _NewFolderScreenState extends ConsumerState<NewFolderScreen> {
  final _name = ValueNotifier('');
  final _chosen = <int>{};

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _make(List<LibraryDocument> documents) async {
    final library = ref.read(libraryProvider.notifier);
    try {
      for (final document in documents) {
        if (_chosen.contains(document.id)) {
          await library.move(document, _name.value);
        }
      }
    } on Object {
      if (mounted) say(context, _foldersFull);
      return;
    }
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final documents = ref.watch(libraryProvider).value?.documents ?? const [];
    return ValueListenableBuilder(
      valueListenable: _name,
      builder: (context, name, field) => SheetScreen(
        title: 'New folder',
        jacket: JacketBar(
          JacketAction(
            'Make folder',
            name.isEmpty || _chosen.isEmpty ? null : () => _make(documents),
          ),
        ),
        children: [
          field!,
          const SectionLabel('Papers to put in it'),
          for (final document in documents)
            TickRow(
              title: paperName(document.name),
              note: document.folder == null ? null : 'In ${document.folder}',
              on: _chosen.contains(document.id),
              onChanged: (on) => setState(
                () =>
                    on ? _chosen.add(document.id) : _chosen.remove(document.id),
              ),
            ),
        ],
      ),
      child: _FolderName(_name, onDone: () => FocusScope.of(context).unfocus()),
    );
  }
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
    return SheetScreen(
      title: folder,
      slivers: [
        SliverList.builder(
          itemCount: documents.length,
          itemBuilder: (context, index) => DocumentRow(
            documents[index],
            key: ValueKey(documents[index].id),
          ),
        ),
      ],
      children: [
        if (documents.isEmpty)
          const Text('This folder is empty, so it is gone from the list.'),
      ],
    );
  }
}
