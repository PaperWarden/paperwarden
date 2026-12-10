import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../documents/merge_backend.dart';
import '../documents/viewer_backend.dart';
import '../src/rust/api/probe.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/document_notices.dart';
import 'viewer_screen.dart';

/// The core the merge screen uses. Tests override it.
final mergeBackendProvider = Provider<MergeBackend>(
  (ref) => CoreMergeBackend(),
);

/// The name offered when saving a merged PDF.
const mergedFileName = 'Merged.pdf';

/// Merges PDFs the user picks into one (#111).
///
/// Each picked file is a private copy (#89), released when it is removed or
/// the screen closes. The merge runs through the job runner: every file is
/// checked first, and qpdf runs in the isolated service. The result stays
/// app-private until the user saves it, and is deleted when the screen
/// closes.
class MergeScreen extends ConsumerStatefulWidget {
  const MergeScreen({super.key});

  @override
  ConsumerState<MergeScreen> createState() => _MergeScreenState();
}

sealed class _Phase {
  const _Phase();
}

/// Choosing files.
final class _Choosing extends _Phase {
  const _Choosing();
}

final class _Merging extends _Phase {
  const _Merging(this.cancel);

  final ViewerCancel cancel;
}

final class _Merged extends _Phase {
  const _Merged(this.result);

  final MergedPdf result;
}

final class _Failed extends _Phase {
  const _Failed(this.kind);

  final BridgeErrorKind kind;
}

class _MergeScreenState extends ConsumerState<MergeScreen> {
  final _files = <PickedPdf>[];
  _Phase _phase = const _Choosing();
  var _picking = false;
  var _saving = false;

  /// Read once: `dispose` still needs it, and `ref` is gone by then.
  late final MergeBackend _backend;

  @override
  void initState() {
    super.initState();
    _backend = ref.read(mergeBackendProvider);
  }

  @override
  void dispose() {
    switch (_phase) {
      case _Merging(:final cancel):
        cancel.cancel();
      case _Merged(:final result):
        _backend.discard(result);
      default:
        break;
    }
    for (final file in _files) {
      file.release();
    }
    super.dispose();
  }

  void _show(String message) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  Future<void> _add() async {
    setState(() => _picking = true);
    final result = await ref.read(documentPickerProvider).pick();
    if (!mounted) {
      if (result is PickedPdf) result.release();
      return;
    }
    setState(() => _picking = false);
    switch (result) {
      case PickedPdf():
        setState(() => _files.add(result));
      case PickCancelled():
        break;
      case PickFailed(:final reason):
        _show(pickFailureMessage(reason));
    }
  }

  void _remove(int index) {
    setState(() => _files.removeAt(index).release());
  }

  /// [to] is the index after removing [from] (`onReorderItem`).
  void _reorder(int from, int to) {
    setState(() {
      final file = _files.removeAt(from);
      _files.insert(to, file);
    });
  }

  Future<void> _merge() async {
    final cancel = ViewerCancel();
    setState(() => _phase = _Merging(cancel));
    _Phase next;
    try {
      next = _Merged(
        await _backend.merge([for (final file in _files) file.path], cancel),
      );
    } on BridgeError catch (error) {
      next = error.kind == BridgeErrorKind.cancelled
          ? const _Choosing()
          : _Failed(error.kind);
    }
    if (!mounted) {
      if (next is _Merged) _backend.discard(next.result);
      return;
    }
    setState(() => _phase = next);
  }

  Future<void> _save(MergedPdf result) async {
    setState(() => _saving = true);
    String? message;
    try {
      if (await _backend.save(result, mergedFileName)) message = savedMessage;
    } on PlatformException {
      message = saveFailedMessage;
    }
    if (!mounted) return;
    setState(() => _saving = false);
    if (message != null) _show(message);
  }

  void _view(MergedPdf result) => Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => ViewerScreen(path: result.path, name: mergedFileName),
        ),
      );

  /// Back to the list, keeping the chosen files.
  void _again() {
    final phase = _phase;
    if (phase is _Merged) _backend.discard(phase.result);
    setState(() => _phase = const _Choosing());
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final phase = _phase;
    return Scaffold(
      backgroundColor: palette.background,
      appBar: AppBar(title: const Text('Merge PDFs')),
      body: SafeArea(
        child: switch (phase) {
          _Choosing() => _ChooseFiles(
              files: _files,
              picking: _picking,
              onAdd: _add,
              onRemove: _remove,
              onReorder: _reorder,
              onMerge: _merge,
            ),
          _Merging(:final cancel) => _Status(
              busy: true,
              title: mergingTitle(_files.length),
              action: TextButton(
                style: TextButton.styleFrom(foregroundColor: palette.text),
                onPressed: cancel.cancel,
                child: const Text('Cancel'),
              ),
            ),
          _Merged(:final result) => _Done(
              result: result,
              count: _files.length,
              saving: _saving,
              onSave: () => _save(result),
              onView: () => _view(result),
              onAgain: _again,
            ),
          _Failed(:final kind) => _Status(
              icon: Icons.error_outline,
              title: mergeFailedTitle,
              body: mergeFailureReason(kind),
              action: OutlinedButton(
                onPressed: _again,
                child: const Text('Back to files'),
              ),
            ),
        },
      ),
    );
  }
}

/// Shown while merging.
String mergingTitle(int count) => 'Merging $count PDFs…';

/// Shown after saving.
const savedMessage = 'Saved';

/// Shown when the file could not be written.
const saveFailedMessage = "Couldn't save the file";

/// Shown when the merge did not finish.
const mergeFailedTitle = "Couldn't merge these files";

/// Why the merge did not finish, in the user's words.
String mergeFailureReason(BridgeErrorKind kind) => switch (kind) {
      BridgeErrorKind.refused =>
        "One of the files isn't a PDF PaperWarden can open, is protected by "
            'a password, or is too large. Open each one in the viewer to find '
            'it, remove it, and try again.',
      BridgeErrorKind.timedOut => 'Merging took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this device to merge these files.",
      _ => 'Something went wrong while merging. Your files were not changed.',
    };

class _ChooseFiles extends StatelessWidget {
  const _ChooseFiles({
    required this.files,
    required this.picking,
    required this.onAdd,
    required this.onRemove,
    required this.onReorder,
    required this.onMerge,
  });

  final List<PickedPdf> files;
  final bool picking;
  final VoidCallback onAdd;
  final void Function(int index) onRemove;
  final void Function(int from, int to) onReorder;
  final VoidCallback onMerge;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final full = files.length >= maxMergeInputs;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(Space.lg, Space.lg, Space.lg, 0),
          child: Text(
            files.isEmpty
                ? 'Add the PDFs to combine. They are merged in the order shown.'
                : 'Drag to change the order. The first file comes first.',
            style: text.bodyMedium?.copyWith(color: palette.textSecondary),
          ),
        ),
        Expanded(
          child: files.isEmpty
              ? Center(
                  child: Icon(Icons.picture_as_pdf_outlined,
                      size: 48, color: palette.textSecondary),
                )
              : ReorderableListView.builder(
                  padding: const EdgeInsets.all(Space.lg),
                  itemCount: files.length,
                  onReorderItem: onReorder,
                  itemBuilder: (context, index) {
                    final file = files[index];
                    return Card(
                      key: ObjectKey(file),
                      color: palette.surface,
                      margin: const EdgeInsets.only(bottom: Space.sm),
                      child: ListTile(
                        leading: Text('${index + 1}', style: text.titleMedium),
                        title: Text(
                          file.name ?? 'PDF ${index + 1}',
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(formatSize(file.size)),
                        trailing: IconButton(
                          tooltip: 'Remove',
                          icon: const Icon(Icons.close),
                          onPressed: () => onRemove(index),
                        ),
                      ),
                    );
                  },
                ),
        ),
        Padding(
          padding: const EdgeInsets.all(Space.lg),
          child: Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: picking || full ? null : onAdd,
                  icon: const Icon(Icons.add),
                  label: const Text('Add PDF'),
                ),
              ),
              const SizedBox(width: Space.md),
              Expanded(
                child: FilledButton.icon(
                  onPressed: files.length < 2 ? null : onMerge,
                  icon: const Icon(Icons.merge_type),
                  label: const Text('Merge'),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _Done extends StatelessWidget {
  const _Done({
    required this.result,
    required this.count,
    required this.saving,
    required this.onSave,
    required this.onView,
    required this.onAgain,
  });

  final MergedPdf result;
  final int count;
  final bool saving;
  final VoidCallback onSave;
  final VoidCallback onView;
  final VoidCallback onAgain;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    return ListView(
      padding: const EdgeInsets.all(Space.lg),
      children: [
        Icon(Icons.check_circle_outline, size: 48, color: palette.accent),
        const SizedBox(height: Space.md),
        Semantics(
          liveRegion: true,
          child: Text(
            'Merged $count PDFs',
            textAlign: TextAlign.center,
            style: text.titleLarge?.copyWith(color: palette.text),
          ),
        ),
        const SizedBox(height: Space.xs),
        Text(
          '${formatSize(result.bytes)}. Save it to keep it: it is deleted '
          'when you leave this screen.',
          textAlign: TextAlign.center,
          style: text.bodyMedium?.copyWith(color: palette.textSecondary),
        ),
        if (result.notices.isNotEmpty) ...[
          const SizedBox(height: Space.lg),
          DocumentNotices(result.notices),
        ],
        const SizedBox(height: Space.xl),
        FilledButton.icon(
          onPressed: saving ? null : onSave,
          icon: const Icon(Icons.save_alt),
          label: const Text('Save to device'),
        ),
        const SizedBox(height: Space.sm),
        OutlinedButton.icon(
          onPressed: onView,
          icon: const Icon(Icons.visibility_outlined),
          label: const Text('View'),
        ),
        const SizedBox(height: Space.sm),
        TextButton(
          style: TextButton.styleFrom(foregroundColor: palette.text),
          onPressed: onAgain,
          child: const Text('Back to files'),
        ),
      ],
    );
  }
}

class _Status extends StatelessWidget {
  const _Status({
    required this.title,
    this.body,
    this.icon,
    this.busy = false,
    this.action,
  });

  final String title;
  final String? body;
  final IconData? icon;
  final bool busy;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(Space.lg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (busy)
              const CircularProgressIndicator()
            else if (icon != null)
              ExcludeSemantics(
                child: Icon(icon, size: 40, color: palette.textSecondary),
              ),
            const SizedBox(height: Space.lg),
            Semantics(
              liveRegion: true,
              child: Text(
                title,
                textAlign: TextAlign.center,
                style: text.titleMedium?.copyWith(color: palette.text),
              ),
            ),
            if (body != null) ...[
              const SizedBox(height: Space.sm),
              Text(
                body!,
                textAlign: TextAlign.center,
                style: text.bodyMedium?.copyWith(color: palette.textSecondary),
              ),
            ],
            if (action != null) ...[
              const SizedBox(height: Space.lg),
              action!,
            ],
          ],
        ),
      ),
    );
  }
}

/// A file size for people: "512 KB", "3.4 MB".
String formatSize(int bytes) {
  const kb = 1024;
  const mb = kb * 1024;
  if (bytes < kb) return '$bytes bytes';
  if (bytes < mb) return '${(bytes / kb).round()} KB';
  return '${(bytes / mb).toStringAsFixed(1)} MB';
}
