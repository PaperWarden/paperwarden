import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_picker.dart';
import '../documents/merge_backend.dart';
import '../documents/viewer_backend.dart';
import '../library/library.dart';
import '../src/rust/api/probe.dart';
import '../theme/tokens.dart';
import '../widgets/file_picking.dart';
import '../widgets/first_page.dart';
import '../widgets/jacket.dart';
import '../widgets/paper.dart';
import '../widgets/screens.dart';
import '../widgets/tool_drawing.dart';
import '../widgets/tool_layouts.dart';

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

  final ResultPdf result;
}

final class _Failed extends _Phase {
  const _Failed(this.kind);

  final BridgeErrorKind kind;
}

class _MergeScreenState extends ConsumerState<MergeScreen> with PicksFile {
  final _files = <PickedPdf>[];
  _Phase _phase = const _Choosing();

  /// How many pages each file has, once its first is drawn.
  final _pages = <PickedPdf, int>{};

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

  Future<void> _add() async {
    final files = await pickFiles(
      limit: maxMergeInputs - _files.length,
      full: 'Merge takes up to $maxMergeInputs PDFs.',
    );
    if (files.isNotEmpty) setState(() => _files.addAll(files));
  }

  void _remove(int index) {
    setState(() {
      final file = _files.removeAt(index);
      _pages.remove(file);
      file.release();
    });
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

  /// Back to the list, keeping the chosen files.
  void _again() {
    final phase = _phase;
    if (phase is _Merged) _backend.discard(phase.result);
    setState(() => _phase = const _Choosing());
  }

  @override
  Widget build(BuildContext context) => switch (_phase) {
        _Choosing() => _files.isEmpty
            ? ToolStart(
                title: 'Merge',
                message:
                    'Put several PDFs together, one after the other, in the '
                    'order you choose.',
                drawing: ToolDrawing.merge,
                action: JacketAction('Choose PDFs', picking ? null : _add),
              )
            : _choosing(context),
        _Merging(:final cancel) => ToolWorking(
            tool: 'Merge',
            status: mergingTitle(_files.length),
            path: _files.first.path,
            onCancel: cancel.cancel,
          ),
        _Merged(:final result) => ToolDone(
            tool: 'Merge',
            title: 'Your PDFs are one',
            result: result,
            name: mergedFileName,
            save: _backend.save,
            noteAs: 'Merge PDFs',
            detail: _total,
            onBack: _again,
            backLabel: 'Back to the PDFs',
          ),
        _Failed(:final kind) => ToolStart(
            title: mergeFailedTitle,
            message: mergeFailureReason(kind),
            drawing: ToolDrawing.merge,
            failed: true,
            action: JacketAction('Back to the PDFs', _again),
          ),
      };

  /// "17 pages", once every file's are known.
  String? get _total {
    if (_pages.length < _files.length) return null;
    final total = _pages.values.fold(0, (sum, pages) => sum + pages);
    return total == 1 ? '1 page' : '$total pages';
  }

  Future<void> _askMove(int index) async {
    final to = await showPaperSheet<int>(
      context,
      title: paperName(_files[index].name ?? 'PDF ${index + 1}'),
      children: (sheet) => [
        PaperRow(
          title: 'Move up',
          off: index == 0 ? 'Already first' : null,
          onTap: () => Navigator.of(sheet).pop(index - 1),
        ),
        PaperRow(
          title: 'Move down',
          off: index == _files.length - 1 ? 'Already last' : null,
          onTap: () => Navigator.of(sheet).pop(index + 1),
        ),
      ],
    );
    if (to != null && mounted) _reorder(index, to);
  }

  Widget _choosing(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final total = _total;
    return SheetScreen(
      title: 'Merge',
      jacket: JacketBar(
        JacketAction(
          _files.length < 2 ? 'Merge' : 'Merge ${_files.length} PDFs',
          _files.length < 2 ? null : _merge,
        ),
      ),
      slivers: [
        SliverReorderableList(
          itemCount: _files.length,
          onReorderItem: _reorder,
          itemBuilder: (context, index) {
            final file = _files[index];
            final name = paperName(file.name ?? 'PDF ${index + 1}');
            return Material(
              key: ObjectKey(file),
              type: MaterialType.transparency,
              child: FileRow(
                path: file.path,
                name: name,
                size: formatSize(file.size),
                onPages: (pages) => setState(() => _pages[file] = pages),
                trailing: [
                  IconButton(
                    tooltip: 'Remove $name',
                    icon: const Icon(Icons.close),
                    onPressed: () => _remove(index),
                  ),
                  ReorderableDragStartListener(
                    index: index,
                    child: IconButton(
                      tooltip: 'Move $name',
                      icon: const Icon(Icons.drag_indicator),
                      onPressed: () => _askMove(index),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.only(top: Space.sm),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (total != null)
                        Text('$total in total', style: text.titleSmall),
                      if (_files.length > 1)
                        const Hint(
                          'Drag the dots, or tap them to move a PDF up or '
                          'down',
                          top: 0,
                        )
                      else
                        const Hint('Add at least one more.', top: 0),
                    ],
                  ),
                ),
                const SizedBox(width: Space.lg),
                LinkButton(
                  'Add PDFs',
                  onPressed:
                      picking || _files.length >= maxMergeInputs ? null : _add,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// Shown while merging.
String mergingTitle(int count) => 'Merging $count PDFs…';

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
        "There isn't enough space on this phone to merge these files.",
      _ => 'Something went wrong while merging. Your files were not changed.',
    };
