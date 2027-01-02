import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_picker.dart';
import '../documents/pdf_tools_backend.dart';
import '../documents/viewer_backend.dart';
import '../src/rust/api/probe.dart';
import '../src/rust/api/transform.dart';
import '../theme/tokens.dart';
import '../widgets/file_picking.dart';
import '../widgets/jacket.dart';
import '../widgets/page_grid.dart';
import '../widgets/paper.dart';
import '../widgets/screens.dart';
import '../widgets/small_pages.dart';
import '../widgets/tool_drawing.dart';
import '../widgets/tool_layouts.dart';
import 'pdf_tool_screen.dart' show pdfToolsBackendProvider;
import 'viewer_screen.dart' show viewerBackendProvider;

/// The most pages one result can list: what the transform accepts.
const maxOrganizedPages = 1000;

/// The name offered when saving: "Report (organized).pdf".
String organizedFileName(String? picked) {
  var stem = picked ?? 'Document';
  if (stem.toLowerCase().endsWith('.pdf')) {
    stem = stem.substring(0, stem.length - 4);
  }
  if (stem.trim().isEmpty) stem = 'Document';
  return '$stem (organized).pdf';
}

/// "3 pages", "1 page".
String pagesCount(int count) => count == 1 ? '1 page' : '$count pages';

/// Why the result was not made, in the user's words.
String organizeFailureReason(BridgeErrorKind kind) => switch (kind) {
      BridgeErrorKind.refused =>
        "This file isn't a PDF PaperWarden can open, is protected by a "
            'password, or is too large. If it has a password, remove it '
            'first with the Password tool.',
      BridgeErrorKind.unreadable => "PaperWarden couldn't read this file.",
      BridgeErrorKind.timedOut => 'This took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this phone for the result.",
      _ => 'Something went wrong. Your file was not changed.',
    };

String tooManyPagesMessage(int pages) =>
    'This PDF has $pages pages. Organize handles up to '
    '$maxOrganizedPages. Use Extract to take a part of it first.';

/// The Organize pages tool: reorder, repeat or remove pages of a PDF and
/// save the result as a new one.
///
/// The picked file is a private copy, released when another is picked or the
/// screen closes. The result is made by qpdf in the isolated service from the
/// listed pages only, so nothing of a page that was left out reaches it.
class OrganizeScreen extends ConsumerStatefulWidget {
  const OrganizeScreen({super.key, this.file});

  /// The PDF to start with, in place of asking for one.
  final PickedPdf? file;

  @override
  ConsumerState<OrganizeScreen> createState() => _OrganizeScreenState();
}

sealed class _Phase {
  const _Phase();
}

final class _Choosing extends _Phase {
  const _Choosing();
}

final class _Loading extends _Phase {
  const _Loading(this.cancel);
  final ViewerCancel cancel;
}

final class _Arranging extends _Phase {
  const _Arranging();
}

final class _Working extends _Phase {
  const _Working(this.cancel);
  final ViewerCancel cancel;
}

final class _Done extends _Phase {
  const _Done(this.result, this.pages);
  final ResultPdf result;
  final int pages;
}

final class _Failed extends _Phase {
  const _Failed(this.title, this.message, this.back);
  final String title;
  final String message;
  final _Phase back;
}

class _OrganizeScreenState extends ConsumerState<OrganizeScreen>
    with PicksFile {
  _Phase _phase = const _Choosing();
  PickedPdf? _file;
  SmallPages? _pages;

  /// The pages of the result, by their numbers in the original.
  var _order = <int>[];

  /// What [_order] was before each change.
  final _before = <List<int>>[];

  /// The chosen place in [_order].
  int? _chosen;

  /// Read once: `dispose` still needs it, and `ref` is gone by then.
  late final PdfToolsBackend _backend;

  @override
  void initState() {
    super.initState();
    _backend = ref.read(pdfToolsBackendProvider);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final file = widget.file;
    if (_file != null || file == null) return;
    _file = file;
    _open(file);
  }

  @override
  void dispose() {
    _leave(_phase);
    _pages?.dispose();
    _file?.release();
    super.dispose();
  }

  /// Stops work or deletes the result of [phase], which is being left.
  void _leave(_Phase phase) {
    switch (phase) {
      case _Loading(:final cancel) || _Working(:final cancel):
        cancel.cancel();
      case _Done(:final result):
        _backend.discard(result);
      default:
        break;
    }
  }

  Future<void> _pick() async {
    final file = await pickFile();
    if (file == null) return;
    _leave(_phase);
    _file?.release();
    _file = file;
    await _open(file);
  }

  /// Draws page 1, which tells how many pages there are.
  Future<void> _open(PickedPdf file) async {
    final cancel = ViewerCancel();
    setState(() => _phase = _Loading(cancel));
    final ratio = MediaQuery.devicePixelRatioOf(context);
    _Phase next;
    try {
      final pages = await SmallPages.open(
        ref.read(viewerBackendProvider),
        file.path,
        width: (110 * ratio).round(),
        cancel: cancel,
      );
      if (!mounted || !identical(_file, file) || cancel.isCancelled) {
        pages.dispose();
        return;
      }
      if (pages.pageCount > maxOrganizedPages) {
        next = _Failed(
          "Can't organize this PDF",
          tooManyPagesMessage(pages.pageCount),
          const _Choosing(),
        );
        pages.dispose();
      } else {
        _pages?.dispose();
        _pages = pages;
        _order = [for (var page = 1; page <= pages.pageCount; page++) page];
        _before.clear();
        _chosen = null;
        next = const _Arranging();
      }
    } on BridgeError catch (error) {
      if (!mounted || !identical(_file, file) || cancel.isCancelled) return;
      next = _Failed(
        "Couldn't open this PDF",
        organizeFailureReason(error.kind),
        const _Choosing(),
      );
    }
    setState(() => _phase = next);
  }

  bool get _changed {
    if (_order.length != _pages?.pageCount) return true;
    for (final (index, page) in _order.indexed) {
      if (page != index + 1) return true;
    }
    return false;
  }

  /// Makes [order] the order, with the page at [chosen] chosen.
  void _change(List<int> order, {int? chosen}) => setState(() {
        _before.add(_order);
        _order = order;
        _chosen = chosen;
      });

  void _undo() => setState(() {
        _order = _before.removeLast();
        _chosen = null;
      });

  void _move(int from, int to) {
    final order = [..._order];
    order.insert(to, order.removeAt(from));
    _change(order, chosen: to);
  }

  void _repeat(int index) =>
      _change([..._order]..insert(index + 1, _order[index]), chosen: index + 1);

  void _remove(int index) {
    final page = _order[index];
    _change([..._order]..removeAt(index));
    say(
      context,
      'Page $page removed',
      action: SnackBarAction(
        label: 'Undo',
        onPressed: () {
          if (mounted && _before.isNotEmpty) _undo();
        },
      ),
    );
  }

  Future<void> _run() async {
    final file = _file;
    if (file == null || _order.isEmpty) return;
    final order = Uint32List.fromList(_order);
    // Its Undo is for the pages, not for what is made of them.
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    final cancel = ViewerCancel();
    setState(() => _phase = _Working(cancel));
    _Phase next;
    try {
      final result = await _backend.transform(
        file.path,
        pdfTransform(PdfTransformKind.arrange, order: order),
        cancel,
      );
      next = _Done(result, order.length);
    } on BridgeError catch (error) {
      next = error.kind == BridgeErrorKind.cancelled
          ? const _Arranging()
          : _Failed(
              "Couldn't make the new PDF",
              organizeFailureReason(error.kind),
              const _Arranging(),
            );
    }
    if (!mounted) {
      _leave(next);
      return;
    }
    setState(() => _phase = next);
  }

  void _go(_Phase phase) {
    _leave(_phase);
    setState(() => _phase = phase);
  }

  @override
  Widget build(BuildContext context) => AsksBeforeLosing(
        edited: () => _phase is! _Done && _before.isNotEmpty,
        message: 'The new order of the pages will be lost.',
        child: switch (_phase) {
          _Choosing() => ToolStart(
              title: 'Organize',
              message:
                  'Put the pages of a PDF in another order, repeat some or '
                  'take some out.',
              drawing: ToolDrawing.organize,
              action: JacketAction('Choose PDF', picking ? null : _pick),
            ),
          _Loading(:final cancel) => ToolWorking(
              tool: 'Organize',
              status: 'Opening…',
              onCancel: () {
                cancel.cancel();
                setState(() => _phase = const _Choosing());
              },
            ),
          _Arranging() => _arranging(context),
          _Working(:final cancel) => ToolWorking(
              tool: 'Organize',
              status: 'Making the new PDF…',
              path: _file?.path,
              onCancel: cancel.cancel,
            ),
          _Done(:final result, :final pages) => ToolDone(
              tool: 'Organize',
              title: 'Your new PDF is ready',
              result: result,
              name: organizedFileName(_file?.name),
              save: _backend.save,
              noteAs: 'Organize pages',
              detail: pagesCount(pages),
              onBack: () => _go(const _Arranging()),
              backLabel: 'Back to the pages',
            ),
          _Failed(:final title, :final message, :final back) => ToolStart(
              title: title,
              message: message,
              drawing: ToolDrawing.organize,
              failed: true,
              action: JacketAction('Back', () => _go(back)),
            ),
        },
      );

  Widget _arranging(BuildContext context) {
    final pages = _pages!;
    final chosen = _chosen;
    final count = _order.length;
    return SheetScreen(
      title: chosen == null
          ? pagesCount(count)
          : 'Page ${chosen + 1} of $count chosen',
      actions: [
        IconButton(
          tooltip: 'Undo',
          icon: const Icon(Icons.undo),
          onPressed: _before.isEmpty ? null : _undo,
        ),
      ],
      above: chosen == null
          ? null
          : PageBar([
              (
                'Earlier',
                chosen == 0 ? null : () => _move(chosen, chosen - 1),
              ),
              (
                'Later',
                chosen == count - 1 ? null : () => _move(chosen, chosen + 1),
              ),
              (
                'Repeat',
                count >= maxOrganizedPages ? null : () => _repeat(chosen),
              ),
              ('Remove', count == 1 ? null : () => _remove(chosen)),
            ]),
      jacket: JacketBar(JacketAction('Make new PDF', _changed ? _run : null)),
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.only(top: Space.sm),
          sliver: SliverGrid.builder(
            gridDelegate: pageGridDelegate(context),
            itemCount: count,
            itemBuilder: (context, index) => MovablePage(
              index: index,
              onMove: _move,
              child: PageChoice(
                label: '${_order[index]}',
                semanticLabel:
                    'Page ${_order[index]}, place ${index + 1} of $count',
                chosen: index == chosen,
                onTap: () =>
                    setState(() => _chosen = index == chosen ? null : index),
                child: SmallPage(pages, _order[index]),
              ),
            ),
          ),
        ),
        SliverToBoxAdapter(
          child: Hint(
            count == 1
                ? 'Tap the page to repeat it.'
                : 'Tap a page to choose it, or hold and drag it to another '
                    'place.',
            top: Space.xl,
          ),
        ),
      ],
    );
  }
}
