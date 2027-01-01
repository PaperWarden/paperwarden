import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_picker.dart';
import '../documents/security_copy.dart';
import '../documents/viewer_backend.dart';
import '../src/rust/api/inspect.dart';
import '../src/rust/api/probe.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/file_picking.dart';
import '../widgets/jacket.dart';
import '../widgets/paper.dart';
import '../widgets/screens.dart';
import '../widgets/tool_drawing.dart';
import '../widgets/tool_layouts.dart';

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

class _SecurityScreenState extends ConsumerState<SecurityScreen>
    with PicksFile {
  _Phase _phase = const _Choosing();

  @override
  void dispose() {
    if (_phase case _Checking(:final cancel)) cancel.cancel();
    super.dispose();
  }

  Future<void> _pick() async {
    final file = await pickFile(picker: ref.read(anyFilePickerProvider));
    if (file != null) await _check(file);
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
  Widget build(BuildContext context) => switch (_phase) {
        _Choosing() => ToolStart(
            title: 'Not sure about a file?',
            message:
                'See what it really is, and if it has macros, scripts or a '
                'false name. Nothing in it is run.',
            drawing: ToolDrawing.securityCheck,
            action: JacketAction('Choose file', picking ? null : _pick),
          ),
        _Checking(:final cancel) => ToolWorking(
            tool: 'Security check',
            status: 'Checking this file…',
            onCancel: cancel.cancel,
          ),
        final _Report report => _report(context, report),
        _Failed(:final kind) => ToolStart(
            title: "Couldn't check this file",
            message: kind == BridgeErrorKind.refused
                ? 'This file is larger than PaperWarden can check safely.'
                : "PaperWarden couldn't read this file.",
            drawing: ToolDrawing.securityCheck,
            failed: true,
            action: JacketAction('Choose another', picking ? null : _pick),
          ),
      };

  Widget _report(BuildContext context, _Report report) {
    final inspection = report.inspection;
    final items = securityItems(inspection);
    final worst = items.firstOrNull?.concern ?? Concern.note;
    final calm = worst == Concern.note;
    final kinds = {for (final finding in inspection.findings) finding.kind};
    final falseName = kinds.contains(InspectedFindingKind.disguisedName) ||
        kinds.contains(InspectedFindingKind.wrongExtension);
    final size = formatSize(report.size);
    return SheetScreen(
      title: verdictTitle(items),
      jacket: JacketBar(
        JacketAction('Check another file', picking ? null : _pick),
      ),
      children: [
        if (calm)
          PaperRow(
            page: true,
            // The file is gone by now, so its page is not shown.
            leading: const PageSlot(),
            title: shownName(report.name),
            note: size,
          )
        else ...[
          const ThickRule(),
          const SizedBox(height: Space.lg),
          _Name(
            shownName(report.name),
            marked: falseName || kinds.contains(InspectedFindingKind.program),
          ),
        ],
        for (final item in items) _Item(item),
        const SizedBox(height: Space.xxl),
        const ThickRule(),
        FactRow('Name says', nameSays(report.name)),
        FactRow(
          'Really is',
          kindName(inspection.kind),
          bad: falseName || kinds.contains(InspectedFindingKind.program),
        ),
        if (calm) ...[
          const FactRow('Macros', 'None'),
          const FactRow('Scripts', 'None'),
        ] else
          FactRow('Size', size),
        const Remark(notAntivirusTitle, notAntivirus),
      ],
    );
  }
}

/// A file's name, large, with the end that says what it is [marked].
class _Name extends StatelessWidget {
  const _Name(this.name, {required this.marked});

  final String name;
  final bool marked;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final dot = marked ? name.lastIndexOf('.') : -1;
    final end = dot < 1 ? name.length : dot;
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(text: name.substring(0, end)),
          if (end < name.length)
            TextSpan(
              text: name.substring(end),
              style: TextStyle(
                color: palette.background,
                backgroundColor: palette.danger,
              ),
            ),
        ],
      ),
      style: Theme.of(context).textTheme.headlineLarge,
    );
  }
}

/// One thing that was found.
class _Item extends StatelessWidget {
  const _Item(this.item);

  final SecurityItem item;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final danger = item.concern == Concern.danger;
    return Padding(
      padding: const EdgeInsets.only(top: Space.lg),
      child: MergeSemantics(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              item.title,
              style: text.titleMedium
                  ?.copyWith(color: danger ? context.palette.danger : null),
            ),
            Text(item.body),
            for (final detail in item.details)
              Text('•  $detail', style: text.bodySmall),
          ],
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
