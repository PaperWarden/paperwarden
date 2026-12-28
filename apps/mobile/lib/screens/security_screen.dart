import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../documents/security_copy.dart';
import '../documents/viewer_backend.dart';
import '../src/rust/api/inspect.dart';
import '../src/rust/api/probe.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/tool_status.dart';
import 'merge_screen.dart' show formatSize;

/// Checks the file at a path, known to the user by a name.
typedef InspectFile = Future<FileInspection> Function(
  String path,
  String? name,
  ViewerCancel cancel,
);

/// The check, in the Rust core. Tests override it.
final inspectFileProvider = Provider<InspectFile>(
  (ref) => (path, name, cancel) async {
    final handle = CancelHandle();
    final release = cancel.onCancel(handle.cancel);
    try {
      return await inspectFile(path: path, name: name, cancel: handle);
    } finally {
      release();
      handle.dispose();
    }
  },
);

/// Picks any file: the check says what it is.
final anyFilePickerProvider = Provider<DocumentPicker>(
  (ref) => DocumentPicker(types: const ['*/*']),
);

/// The security check (roadmap phase 8): what a file really is and what in
/// it could act on its own or mislead, before the user opens it elsewhere.
///
/// It reads a private copy, which is deleted when the check ends, and runs,
/// opens or fetches nothing.
class SecurityScreen extends ConsumerStatefulWidget {
  const SecurityScreen({super.key});

  @override
  ConsumerState<SecurityScreen> createState() => _SecurityScreenState();
}

sealed class _Phase {
  const _Phase();
}

final class _Choosing extends _Phase {
  const _Choosing();
}

final class _Checking extends _Phase {
  const _Checking(this.cancel);
  final ViewerCancel cancel;
}

final class _Report extends _Phase {
  const _Report(this.name, this.size, this.inspection);
  final String? name;
  final int size;
  final FileInspection inspection;
}

final class _Failed extends _Phase {
  const _Failed(this.kind);
  final BridgeErrorKind kind;
}

class _SecurityScreenState extends ConsumerState<SecurityScreen> {
  _Phase _phase = const _Choosing();
  var _picking = false;

  @override
  void dispose() {
    if (_phase case _Checking(:final cancel)) cancel.cancel();
    super.dispose();
  }

  Future<void> _pick() async {
    setState(() => _picking = true);
    final result = await ref.read(anyFilePickerProvider).pick();
    if (!mounted) {
      if (result is PickedPdf) result.release();
      return;
    }
    setState(() => _picking = false);
    switch (result) {
      case PickedPdf():
        await _check(result);
      case PickCancelled():
        break;
      case PickFailed(:final reason):
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(pickFailureMessage(reason))));
    }
  }

  Future<void> _check(PickedPdf file) async {
    final cancel = ViewerCancel();
    setState(() => _phase = _Checking(cancel));
    _Phase next;
    try {
      final inspection =
          await ref.read(inspectFileProvider)(file.path, file.name, cancel);
      next = _Report(file.name, file.size, inspection);
    } on BridgeError catch (error) {
      next = error.kind == BridgeErrorKind.cancelled
          ? const _Choosing()
          : _Failed(error.kind);
    } finally {
      file.release();
    }
    if (mounted) setState(() => _phase = next);
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return Scaffold(
      backgroundColor: palette.background,
      appBar: AppBar(title: const Text('Security check')),
      body: SafeArea(
        child: switch (_phase) {
          _Choosing() => _page(
              context,
              button: 'Choose file',
              children: [
                Text(
                  'Got a file you are not sure about? Check it before you open '
                  'it. PaperWarden shows what it really is and whether it has '
                  'macros, scripts, disguised names or content loaded from '
                  'elsewhere. Nothing in it is opened or run.',
                  style: Theme.of(context)
                      .textTheme
                      .bodyMedium
                      ?.copyWith(color: palette.textSecondary),
                ),
                const SizedBox(height: Space.xl),
                Icon(Icons.security, size: 48, color: palette.textSecondary),
              ],
            ),
          _Checking(:final cancel) => ToolStatus(
              busy: true,
              title: 'Checking this file…',
              action: TextButton(
                style: TextButton.styleFrom(foregroundColor: palette.text),
                onPressed: cancel.cancel,
                child: const Text('Cancel'),
              ),
            ),
          final _Report report => _page(
              context,
              button: 'Check another file',
              children: _reportRows(context, report),
            ),
          _Failed(:final kind) => ToolStatus(
              icon: Icons.error_outline,
              title: "Couldn't check this file",
              body: kind == BridgeErrorKind.refused
                  ? 'This file is larger than PaperWarden can check safely.'
                  : "PaperWarden couldn't read this file.",
              action: OutlinedButton(
                onPressed: () => setState(() => _phase = const _Choosing()),
                child: const Text('Back'),
              ),
            ),
        },
      ),
    );
  }

  Widget _page(
    BuildContext context, {
    required String button,
    required List<Widget> children,
  }) =>
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(Space.lg),
              children: children,
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(Space.lg),
            child: OutlinedButton.icon(
              onPressed: _picking ? null : _pick,
              icon: const Icon(Icons.folder_open),
              label: Text(button),
            ),
          ),
        ],
      );

  List<Widget> _reportRows(BuildContext context, _Report report) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final items = securityItems(report.inspection);
    final secondary = text.bodyMedium?.copyWith(color: palette.textSecondary);
    return [
      Card(
        color: palette.surface,
        margin: EdgeInsets.zero,
        child: ListTile(
          leading: const Icon(Icons.insert_drive_file_outlined),
          title: Text(
            shownName(report.name),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            '${kindName(report.inspection.kind)} · ${formatSize(report.size)}',
            style: text.bodySmall?.copyWith(color: palette.textSecondary),
          ),
        ),
      ),
      const SizedBox(height: Space.lg),
      Semantics(
        header: true,
        liveRegion: true,
        child: Text(verdictTitle(items), style: text.titleMedium),
      ),
      const SizedBox(height: Space.md),
      for (final item in items) ...[
        _itemCard(context, item),
        const SizedBox(height: Space.sm),
      ],
      const SizedBox(height: Space.sm),
      Text(notAntivirus, style: secondary),
    ];
  }

  Widget _itemCard(BuildContext context, SecurityItem item) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final (icon, color) = switch (item.concern) {
      Concern.danger => (Icons.gpp_bad_outlined, palette.accent),
      Concern.caution => (Icons.warning_amber, palette.warning),
      Concern.note => (Icons.info_outline, palette.textSecondary),
    };
    final small = text.bodySmall?.copyWith(color: palette.textSecondary);
    return MergeSemantics(
      child: Card(
        color: palette.surface,
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(Space.md),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ExcludeSemantics(child: Icon(icon, color: color)),
              const SizedBox(width: Space.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(item.title, style: text.titleSmall),
                    const SizedBox(height: Space.xs),
                    Text(
                      item.body,
                      style: text.bodyMedium
                          ?.copyWith(color: palette.textSecondary),
                    ),
                    for (final detail in item.details)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text('• $detail', style: small),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// [name] with characters that change how it is displayed made visible, so
/// the report never repeats a disguise.
String shownName(String? name) => (name ?? 'File').replaceAll(
      RegExp('[\u0000-\u001F\u007F-\u009F\u200B-\u200F\u202A-\u202E'
          '\u2060-\u2069\uFEFF]'),
      '\uFFFD',
    );
