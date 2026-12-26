import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../documents/pdf_tools_backend.dart';
import '../documents/viewer_backend.dart';
import '../library/library.dart';
import '../src/rust/api/probe.dart';
import '../src/rust/api/transform.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/document_notices.dart';
import '../widgets/tool_status.dart';
import 'merge_screen.dart' show formatSize, saveFailedMessage, savedMessage;
import 'pdf_tool_screen.dart' show pdfToolsBackendProvider;
import 'viewer_screen.dart';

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

/// What the result will be, in words: "4 pages from 3: 1 repeated, 2 left
/// out" is too much, so: "3 pages → 4 pages".
String organizedSummary(int before, int after) =>
    '${pagesCount(before)} → ${pagesCount(after)}';

/// Why the result was not made, in the user's words.
String organizeFailureReason(BridgeErrorKind kind) => switch (kind) {
      BridgeErrorKind.refused =>
        "This file isn't a PDF PaperWarden can open, is protected by a "
            'password, or is too large. If it has a password, remove it '
            'first with Remove password.',
      BridgeErrorKind.unreadable => "PaperWarden couldn't read this file.",
      BridgeErrorKind.timedOut => 'This took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this device for the result.",
      _ => 'Something went wrong. Your file was not changed.',
    };

String tooManyPagesMessage(int pages) =>
    'This PDF has $pages pages. Organize pages handles up to '
    '$maxOrganizedPages. Use Extract pages to take a part of it first.';

/// The Organize pages tool: reorder, repeat or remove pages of a PDF and
/// save the result as a new one.
///
/// The picked file is a private copy, released when another is picked or the
/// screen closes. The result is made by qpdf in the isolated service from the
/// listed pages only, so nothing of a page that was left out reaches it.
class OrganizeScreen extends ConsumerStatefulWidget {
  const OrganizeScreen({super.key});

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

/// One page of the result: [page] is its page number in the original. Two
/// entries can share a page; [id] tells them apart.
class _Entry {
  const _Entry(this.id, this.page);
  final int id;
  final int page;
}

class _OrganizeScreenState extends ConsumerState<OrganizeScreen> {
  _Phase _phase = const _Choosing();
  PickedPdf? _file;
  var _picking = false;
  var _saving = false;

  /// Pages in the picked file.
  var _pageCount = 0;
  var _entries = <_Entry>[];
  var _nextId = 0;

  /// Thumbnails, by page number from 1, drawn one at a time as rows appear.
  final _thumbnails = <int, Future<ui.Image?>>{};
  final _drawn = <PageImage>[];
  var _drawing = Future<void>.value();
  ViewerCancel? _thumbCancel;

  /// Read once: `dispose` still needs them, and `ref` is gone by then.
  late final PdfToolsBackend _backend;
  late final ViewerBackend _viewer;

  @override
  void initState() {
    super.initState();
    _backend = ref.read(pdfToolsBackendProvider);
    _viewer = ref.read(viewerBackendProvider);
  }

  @override
  void dispose() {
    _leave(_phase);
    _clearThumbnails();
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

  void _clearThumbnails() {
    _thumbCancel?.cancel();
    _thumbCancel = null;
    _thumbnails.clear();
    for (final page in _drawn) {
      page.dispose();
    }
    _drawn.clear();
    _drawing = Future<void>.value();
  }

  /// Page [number]'s thumbnail, or null if it can't be drawn.
  Future<ui.Image?> _thumbnail(int number, double ratio) {
    final file = _file;
    final cancel = _thumbCancel;
    if (file == null || cancel == null) return Future.value();
    return _thumbnails.putIfAbsent(number, () {
      final next = _drawing.then((_) async {
        if (cancel.isCancelled) return null;
        try {
          final page = await _viewer.render(
            file.path,
            page: number - 1,
            maxWidth: (60 * ratio).round(),
            maxHeight: (80 * ratio).round(),
            cancel: cancel,
          );
          if (cancel.isCancelled) {
            page.dispose();
            return null;
          }
          _drawn.add(page);
          return page.image;
        } on BridgeError {
          return null;
        }
      });
      _drawing = next.then((_) {});
      return next;
    });
  }

  void _show(String message) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  Future<void> _pick() async {
    setState(() => _picking = true);
    final result = await ref.read(documentPickerProvider).pick();
    if (!mounted) {
      if (result is PickedPdf) result.release();
      return;
    }
    setState(() => _picking = false);
    switch (result) {
      case PickedPdf():
        _leave(_phase);
        _clearThumbnails();
        _file?.release();
        _file = result;
        await _open(result);
      case PickCancelled():
        break;
      case PickFailed(:final reason):
        _show(pickFailureMessage(reason));
    }
  }

  /// Draws page 1, which tells how many pages there are.
  Future<void> _open(PickedPdf file) async {
    final cancel = ViewerCancel();
    setState(() => _phase = _Loading(cancel));
    final ratio = MediaQuery.devicePixelRatioOf(context);
    _Phase next;
    try {
      final page = await _viewer.render(
        file.path,
        page: 0,
        maxWidth: (60 * ratio).round(),
        maxHeight: (80 * ratio).round(),
        cancel: cancel,
      );
      if (!mounted || !identical(_file, file) || cancel.isCancelled) {
        page.dispose();
        return;
      }
      _pageCount = page.pageCount;
      if (_pageCount > maxOrganizedPages) {
        page.dispose();
        next = _Failed(
          "Can't organize this PDF",
          tooManyPagesMessage(_pageCount),
          const _Choosing(),
        );
      } else {
        _thumbCancel = ViewerCancel();
        _drawn.add(page);
        _thumbnails[1] = Future.value(page.image);
        _reset();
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

  /// Every page, in order.
  void _reset() {
    _nextId = 0;
    _entries = [
      for (var page = 1; page <= _pageCount; page++) _Entry(_nextId++, page),
    ];
  }

  bool get _changed {
    if (_entries.length != _pageCount) return true;
    for (final (index, entry) in _entries.indexed) {
      if (entry.page != index + 1) return true;
    }
    return false;
  }

  void _move(int from, int to) {
    setState(() => _entries.insert(to, _entries.removeAt(from)));
  }

  void _repeat(int index) {
    if (_entries.length >= maxOrganizedPages) return;
    setState(() {
      _entries.insert(index + 1, _Entry(_nextId++, _entries[index].page));
    });
  }

  void _remove(int index) {
    if (_entries.length <= 1) return;
    setState(() => _entries.removeAt(index));
  }

  Future<void> _run() async {
    final file = _file;
    if (file == null || _entries.isEmpty) return;
    final order = [for (final entry in _entries) entry.page];
    final cancel = ViewerCancel();
    setState(() => _phase = _Working(cancel));
    _Phase next;
    try {
      final result = await _backend.transform(
        file.path,
        PdfTransform(
          kind: PdfTransformKind.arrange,
          quarterTurns: 0,
          firstPage: 1,
          password: '',
          ownerPassword: '',
          compressLevel: PdfCompressLevel.balanced,
          clean: noClean,
          order: Uint32List.fromList(order),
        ),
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

  Future<void> _save(ResultPdf result) async {
    setState(() => _saving = true);
    String? message;
    try {
      if (await _backend.save(result, organizedFileName(_file?.name))) {
        message = savedMessage;
        noteSaved(ref, 'Organize pages', organizedFileName(_file?.name));
      }
    } on PlatformException {
      message = saveFailedMessage;
    }
    if (!mounted) return;
    setState(() => _saving = false);
    if (message != null) _show(message);
  }

  void _view(ResultPdf result) => Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => ViewerScreen(
            path: result.path,
            name: organizedFileName(_file?.name),
          ),
        ),
      );

  void _go(_Phase phase) {
    _leave(_phase);
    setState(() => _phase = phase);
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final phase = _phase;
    return Scaffold(
      backgroundColor: palette.background,
      appBar: AppBar(title: const Text('Organize pages')),
      body: SafeArea(
        child: switch (phase) {
          _Choosing() => _choosing(context),
          _Loading(:final cancel) => ToolStatus(
              busy: true,
              title: 'Opening…',
              action: TextButton(
                style: TextButton.styleFrom(foregroundColor: palette.text),
                onPressed: () {
                  cancel.cancel();
                  setState(() => _phase = const _Choosing());
                },
                child: const Text('Cancel'),
              ),
            ),
          _Arranging() => _arranging(context),
          _Working(:final cancel) => ToolStatus(
              busy: true,
              title: 'Making the new PDF…',
              action: TextButton(
                style: TextButton.styleFrom(foregroundColor: palette.text),
                onPressed: cancel.cancel,
                child: const Text('Cancel'),
              ),
            ),
          _Done(:final result, :final pages) => _done(context, result, pages),
          _Failed(:final title, :final message, :final back) => ToolStatus(
              icon: Icons.error_outline,
              title: title,
              body: message,
              action: OutlinedButton(
                onPressed: () => _go(back),
                child: const Text('Back'),
              ),
            ),
        },
      ),
    );
  }

  Widget _buttons(List<Widget> buttons) => Padding(
        padding: const EdgeInsets.all(Space.lg),
        child: Row(
          children: [
            for (final (index, button) in buttons.indexed) ...[
              if (index > 0) const SizedBox(width: Space.md),
              Expanded(child: button),
            ],
          ],
        ),
      );

  Widget _chooseButton({required String label}) => OutlinedButton.icon(
        onPressed: _picking ? null : _pick,
        icon: const Icon(Icons.folder_open),
        label: Text(label),
      );

  Widget _choosing(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(Space.lg),
            children: [
              Text(
                'Choose a PDF, then drag its pages into a new order, repeat '
                'a page or remove the ones you don\'t want. The result is a '
                'new PDF; the original is not changed.',
                style: text.bodyMedium?.copyWith(color: palette.textSecondary),
              ),
              const SizedBox(height: Space.xl),
              Icon(Icons.reorder, size: 48, color: palette.textSecondary),
            ],
          ),
        ),
        _buttons([_chooseButton(label: 'Choose PDF')]),
      ],
    );
  }

  Widget _arranging(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final ratio = MediaQuery.devicePixelRatioOf(context);
    final file = _file;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(Space.lg, Space.lg, Space.lg, 0),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      file?.name ?? 'PDF',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: text.titleMedium,
                    ),
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        organizedSummary(_pageCount, _entries.length),
                        style: text.bodyMedium
                            ?.copyWith(color: palette.textSecondary),
                      ),
                    ),
                  ],
                ),
              ),
              TextButton(
                onPressed: _changed ? () => setState(_reset) : null,
                child: const Text('Reset'),
              ),
            ],
          ),
        ),
        Expanded(
          child: ReorderableListView.builder(
            padding: const EdgeInsets.all(Space.lg),
            buildDefaultDragHandles: false,
            itemCount: _entries.length,
            onReorderItem: _move,
            itemBuilder: (context, index) {
              final entry = _entries[index];
              return Padding(
                key: ValueKey(entry.id),
                padding: const EdgeInsets.only(bottom: Space.sm),
                child: _row(context, index, entry, ratio),
              );
            },
          ),
        ),
        _buttons([
          _chooseButton(label: 'Change'),
          FilledButton.icon(
            onPressed: _changed && _entries.isNotEmpty ? _run : null,
            icon: const Icon(Icons.check),
            label: Text('Make ${pagesCount(_entries.length)}'),
          ),
        ]),
      ],
    );
  }

  Widget _row(BuildContext context, int index, _Entry entry, double ratio) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final repeated = _entries.where((other) => other.page == entry.page).length;
    return Card(
      color: palette.surface,
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(
            horizontal: Space.sm, vertical: Space.xs),
        child: Row(
          children: [
            _Thumbnail(future: _thumbnail(entry.page, ratio)),
            const SizedBox(width: Space.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Page ${entry.page}', style: text.titleSmall),
                  Text(
                    repeated > 1
                        ? 'Position ${index + 1} · repeated'
                        : 'Position ${index + 1}',
                    style:
                        text.bodySmall?.copyWith(color: palette.textSecondary),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: 'Repeat page ${entry.page}',
              onPressed: _entries.length >= maxOrganizedPages
                  ? null
                  : () => _repeat(index),
              icon: const Icon(Icons.copy_outlined),
            ),
            IconButton(
              tooltip: 'Remove page ${entry.page}',
              onPressed: _entries.length <= 1 ? null : () => _remove(index),
              icon: const Icon(Icons.delete_outline),
            ),
            ReorderableDragStartListener(
              index: index,
              child: const Padding(
                padding: EdgeInsets.all(Space.sm),
                child: Icon(Icons.drag_handle),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _done(BuildContext context, ResultPdf result, int pages) {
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
            'Your new PDF is ready',
            textAlign: TextAlign.center,
            style: text.titleLarge?.copyWith(color: palette.text),
          ),
        ),
        const SizedBox(height: Space.xs),
        Text(
          '${pagesCount(pages)}, ${formatSize(result.bytes)}. Save it to '
          'keep it: it is deleted when you leave this screen.',
          textAlign: TextAlign.center,
          style: text.bodyMedium?.copyWith(color: palette.textSecondary),
        ),
        if (result.notices.isNotEmpty) ...[
          const SizedBox(height: Space.lg),
          DocumentNotices(result.notices),
        ],
        const SizedBox(height: Space.xl),
        FilledButton.icon(
          onPressed: _saving ? null : () => _save(result),
          icon: const Icon(Icons.save_alt),
          label: const Text('Save to device'),
        ),
        const SizedBox(height: Space.sm),
        OutlinedButton.icon(
          onPressed: () => _view(result),
          icon: const Icon(Icons.visibility_outlined),
          label: const Text('View'),
        ),
        const SizedBox(height: Space.sm),
        TextButton(
          style: TextButton.styleFrom(foregroundColor: palette.text),
          onPressed: () => _go(const _Arranging()),
          child: const Text('Back'),
        ),
      ],
    );
  }
}

/// A page's thumbnail, once drawn.
class _Thumbnail extends StatelessWidget {
  const _Thumbnail({required this.future});

  final Future<ui.Image?> future;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return ExcludeSemantics(
      child: SizedBox(
        width: 48,
        height: 64,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: palette.background,
            border: Border.all(color: palette.textSecondary.withAlpha(60)),
          ),
          child: FutureBuilder<ui.Image?>(
            future: future,
            builder: (context, snapshot) {
              final image = snapshot.data;
              if (image == null) {
                return snapshot.connectionState == ConnectionState.done
                    ? Icon(Icons.description_outlined,
                        color: palette.textSecondary)
                    : const SizedBox.shrink();
              }
              return RawImage(image: image, fit: BoxFit.contain);
            },
          ),
        ),
      ),
    );
  }
}
