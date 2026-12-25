import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/batch.dart';
import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../documents/result_files.dart';
import '../documents/viewer_backend.dart';
import '../library/library.dart';
import '../src/rust/api/probe.dart';
import '../src/rust/api/transform.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/tool_status.dart';
import 'merge_screen.dart' show formatSize, saveFailedMessage;
import 'viewer_screen.dart' show documentPickerProvider;

/// The name offered when saving: "Report (batch).pdf".
String batchFileName(String name) {
  var stem = name;
  if (stem.toLowerCase().endsWith('.pdf')) {
    stem = stem.substring(0, stem.length - 4);
  }
  if (stem.trim().isEmpty) stem = 'Document';
  return '$stem (batch).pdf';
}

/// Why one PDF of a batch did not finish, in the user's words.
String batchFailureReason(BridgeErrorKind kind) => switch (kind) {
      BridgeErrorKind.refused =>
        "Can't be opened: it isn't a PDF PaperWarden can read, has a "
            'password, or is too large.',
      BridgeErrorKind.unreadable => "The file couldn't be read.",
      BridgeErrorKind.timedOut => 'Took too long and was stopped.',
      BridgeErrorKind.storage => 'Not enough space on this device.',
      _ => 'Something went wrong. The original was not changed.',
    };

/// "Added 20 PDFs at most", and what could not be added.
String? pickedSeveralMessage(PickedSeveral picked) {
  if (picked.left > 0) {
    return 'A batch takes up to $maxBatchFiles PDFs. ${picked.left} not added.';
  }
  return switch (picked.failures) {
    [] => null,
    [final one] => pickFailureMessage(one),
    final several => "${several.length} files couldn't be added.",
  };
}

extension on BatchStep {
  IconData get icon => switch (this) {
        BatchStep.repair => Icons.build_outlined,
        BatchStep.clean => Icons.cleaning_services_outlined,
        BatchStep.rotate => Icons.rotate_right,
        BatchStep.compress => Icons.compress,
        BatchStep.protect => Icons.lock_outline,
      };

  String get title => switch (this) {
        BatchStep.repair => 'Repair',
        BatchStep.clean => 'Remove hidden data',
        BatchStep.rotate => 'Rotate pages',
        BatchStep.compress => 'Compress',
        BatchStep.protect => 'Add password',
      };

  String get subtitle => switch (this) {
        BatchStep.repair => 'Write damaged PDFs again',
        BatchStep.clean => 'Properties, scripts and attached files. Comments '
            'and links stay',
        BatchStep.rotate => 'Turn every page',
        BatchStep.compress => 'Make photos and scans smaller',
        BatchStep.protect => 'The same password for every PDF',
      };
}

/// Runs the same steps on several PDFs (roadmap phase 11).
///
/// Every picked file is a private copy, released when it is removed or the
/// screen closes. Results stay app-private until the user saves them all
/// into a folder, and are deleted when the screen closes.
class BatchScreen extends ConsumerStatefulWidget {
  const BatchScreen({super.key});

  @override
  ConsumerState<BatchScreen> createState() => _BatchScreenState();
}

sealed class _Phase {
  const _Phase();
}

final class _Choosing extends _Phase {
  const _Choosing();
}

final class _Working extends _Phase {
  const _Working(this.cancel, this.index);
  final ViewerCancel cancel;
  final int index;
}

final class _Done extends _Phase {
  const _Done(this.outcomes, this.stopped);
  final List<BatchOutcome> outcomes;

  /// Whether the user cancelled before the last file.
  final bool stopped;

  List<BatchDone> get done => outcomes.whereType<BatchDone>().toList();
}

class _BatchScreenState extends ConsumerState<BatchScreen> {
  final _files = <PickedPdf>[];
  _Phase _phase = const _Choosing();
  var _plan = const BatchPlan();
  var _saved = const <String, BatchPlan>{};
  var _picking = false;
  var _saving = false;
  var _hidden = true;
  final _password = TextEditingController();
  final _confirm = TextEditingController();

  /// Read once: `dispose` still needs it, and `ref` is gone by then.
  late final BatchRunner _runner;

  @override
  void initState() {
    super.initState();
    _runner = ref.read(batchRunnerProvider);
    _loadSaved();
  }

  @override
  void dispose() {
    _leave(_phase);
    for (final file in _files) {
      file.release();
    }
    _password.dispose();
    _confirm.dispose();
    super.dispose();
  }

  void _leave(_Phase phase) {
    switch (phase) {
      case _Working(:final cancel):
        cancel.cancel();
      case _Done(:final done):
        for (final one in done) {
          _runner.discard(one.result);
        }
      case _Choosing():
        break;
    }
  }

  void _show(String message) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  Future<void> _loadSaved() async {
    try {
      final saved = await ref.read(savedBatchesProvider)?.all();
      if (mounted && saved != null) setState(() => _saved = saved);
    } on BridgeError {
      // Saved steps are a convenience: the tool works without them.
    }
  }

  Future<void> _saveSteps() async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => const _NameDialog(),
    );
    if (name == null || !mounted) return;
    try {
      await ref.read(savedBatchesProvider)?.save(name, _plan);
    } on BridgeError {
      if (mounted) _show("Couldn't save these steps");
    }
    await _loadSaved();
  }

  Future<void> _deleteSteps(String name) async {
    try {
      await ref.read(savedBatchesProvider)?.delete(name);
    } on BridgeError {
      if (mounted) _show("Couldn't delete these steps");
    }
    await _loadSaved();
  }

  Future<void> _add() async {
    setState(() => _picking = true);
    final picked = await ref
        .read(documentPickerProvider)
        .pickSeveral(maxBatchFiles - _files.length);
    if (!mounted) {
      for (final file in picked.files) {
        file.release();
      }
      return;
    }
    setState(() {
      _picking = false;
      _files.addAll(picked.files);
    });
    if (pickedSeveralMessage(picked) case final message?) _show(message);
  }

  bool get _ready =>
      _files.isNotEmpty &&
      _plan.steps.isNotEmpty &&
      (!_plan.steps.contains(BatchStep.protect) ||
          (_password.text.isNotEmpty && _password.text == _confirm.text));

  Future<void> _run() async {
    FocusScope.of(context).unfocus();
    final cancel = ViewerCancel();
    setState(() => _phase = _Working(cancel, 0));
    final outcomes = await _runner.run(
      [
        for (final (index, file) in _files.indexed)
          (
            path: file.path,
            size: file.size,
            name: file.name ?? 'PDF ${index + 1}',
          ),
      ],
      _plan,
      _password.text,
      cancel,
      onStart: (index) {
        if (mounted) setState(() => _phase = _Working(cancel, index));
      },
    );
    final next = outcomes.isEmpty
        ? const _Choosing()
        : _Done(outcomes, outcomes.length < _files.length);
    if (!mounted) {
      _leave(next);
      return;
    }
    setState(() {
      _phase = next;
      // Passwords are not kept once used.
      if (next is _Done) {
        _password.clear();
        _confirm.clear();
      }
    });
  }

  Future<void> _saveAll(List<BatchDone> done) async {
    setState(() => _saving = true);
    String? message;
    try {
      final saved = await _runner.saveAll([
        for (final one in done)
          (file: one.result, name: batchFileName(one.input.name)),
      ]);
      if (saved != null) {
        message = saved == 1 ? 'Saved 1 PDF' : 'Saved $saved PDFs';
        // The folder's files are not remembered: no lasting access is kept.
        noteSaved(
          ref,
          'Batch',
          saved == 1 ? batchFileName(done.first.input.name) : '$saved PDFs',
          pdf: false,
        );
      }
    } on SaveAllFailed catch (error) {
      message = 'Saving stopped after ${error.saved} of ${done.length} PDFs. '
          'Check there is space on the device, then try again.';
    } on PlatformException {
      message = saveFailedMessage;
    }
    if (!mounted) return;
    setState(() => _saving = false);
    if (message != null) _show(message);
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final phase = _phase;
    return Scaffold(
      backgroundColor: palette.background,
      appBar: AppBar(title: const Text('Batch')),
      body: SafeArea(
        child: switch (phase) {
          _Choosing() => _choosing(context),
          _Working(:final cancel, :final index) => ToolStatus(
              busy: true,
              title: 'Working on PDF ${index + 1} of ${_files.length}…',
              body: _files[index].name,
              action: TextButton(
                style: TextButton.styleFrom(foregroundColor: palette.text),
                onPressed: cancel.cancel,
                child: const Text('Stop'),
              ),
            ),
          _Done() => _done(context, phase),
        },
      ),
    );
  }

  Widget _heading(BuildContext context, String title) => Semantics(
        header: true,
        child: Text(title, style: Theme.of(context).textTheme.titleMedium),
      );

  Widget _choosing(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final canSave = ref.watch(savedBatchesProvider) != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(Space.lg),
            children: [
              Text(
                'Do the same to several PDFs at once. You get new copies; the '
                'originals are not changed. A digitally signed PDF is no '
                'longer signed in its copy.',
                style: text.bodyMedium?.copyWith(color: palette.textSecondary),
              ),
              const SizedBox(height: Space.lg),
              _heading(context, 'PDFs (${_files.length} of $maxBatchFiles)'),
              const SizedBox(height: Space.sm),
              if (_files.isEmpty)
                Text(
                  'Add the PDFs to work on.',
                  style:
                      text.bodyMedium?.copyWith(color: palette.textSecondary),
                ),
              for (final (index, file) in _files.indexed)
                Card(
                  key: ObjectKey(file),
                  color: palette.surface,
                  margin: const EdgeInsets.only(bottom: Space.sm),
                  child: ListTile(
                    title: Text(
                      file.name ?? 'PDF ${index + 1}',
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(formatSize(file.size)),
                    trailing: IconButton(
                      tooltip: 'Remove',
                      icon: const Icon(Icons.close),
                      onPressed: () =>
                          setState(() => _files.removeAt(index).release()),
                    ),
                  ),
                ),
              const SizedBox(height: Space.lg),
              _heading(context, 'Steps'),
              if (_saved.isNotEmpty) ...[
                const SizedBox(height: Space.sm),
                Wrap(
                  spacing: Space.sm,
                  children: [
                    for (final MapEntry(key: name, value: plan)
                        in _saved.entries)
                      InputChip(
                        label: Text(name),
                        tooltip: 'Use these steps',
                        onPressed: () => setState(() => _plan = plan),
                        deleteButtonTooltipMessage: 'Delete $name',
                        onDeleted: () => _deleteSteps(name),
                      ),
                  ],
                ),
              ],
              for (final step in BatchStep.values) ..._step(context, step),
              if (canSave)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TextButton.icon(
                    onPressed: _plan.steps.isEmpty ? null : _saveSteps,
                    icon: const Icon(Icons.bookmark_add_outlined),
                    label: const Text('Save these steps'),
                  ),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(Space.lg),
          child: Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed:
                      _picking || _files.length >= maxBatchFiles ? null : _add,
                  icon: const Icon(Icons.add),
                  label: const Text('Add PDFs'),
                ),
              ),
              const SizedBox(width: Space.md),
              Expanded(
                child: FilledButton.icon(
                  onPressed: _ready ? _run : null,
                  icon: const Icon(Icons.play_arrow),
                  label: const Text('Start'),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  List<Widget> _step(BuildContext context, BatchStep step) {
    final on = _plan.steps.contains(step);
    return [
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        secondary: Icon(step.icon),
        title: Text(step.title),
        subtitle: Text(step.subtitle),
        value: on,
        onChanged: (value) => setState(() {
          _plan = _plan.copyWith(
            steps:
                value ? {..._plan.steps, step} : _plan.steps.difference({step}),
          );
        }),
      ),
      if (on && step == BatchStep.rotate)
        SegmentedButton<int>(
          segments: const [
            ButtonSegment(
                value: 1, icon: Icon(Icons.rotate_right), label: Text('Right')),
            ButtonSegment(value: 2, label: Text('180°')),
            ButtonSegment(
                value: 3, icon: Icon(Icons.rotate_left), label: Text('Left')),
          ],
          selected: {_plan.quarterTurns},
          onSelectionChanged: (value) => setState(
            () => _plan = _plan.copyWith(quarterTurns: value.single),
          ),
        ),
      if (on && step == BatchStep.compress)
        SegmentedButton<PdfCompressLevel>(
          segments: const [
            ButtonSegment(
                value: PdfCompressLevel.balanced, label: Text('Balanced')),
            ButtonSegment(
                value: PdfCompressLevel.smallest, label: Text('Smallest')),
          ],
          selected: {_plan.level},
          onSelectionChanged: (value) =>
              setState(() => _plan = _plan.copyWith(level: value.single)),
        ),
      if (on && step == BatchStep.protect) ...[
        const SizedBox(height: Space.sm),
        _passwordField('Password', _password),
        const SizedBox(height: Space.md),
        _passwordField(
          'Confirm password',
          _confirm,
          error: _confirm.text.isNotEmpty && _password.text != _confirm.text
              ? "The passwords don't match"
              : null,
        ),
      ],
    ];
  }

  Widget _passwordField(
    String label,
    TextEditingController controller, {
    String? error,
  }) =>
      TextField(
        controller: controller,
        obscureText: _hidden,
        autocorrect: false,
        enableSuggestions: false,
        enableIMEPersonalizedLearning: false,
        keyboardType: TextInputType.visiblePassword,
        onChanged: (_) => setState(() {}),
        decoration: InputDecoration(
          labelText: label,
          errorText: error,
          border: const OutlineInputBorder(),
          suffixIcon: IconButton(
            tooltip: _hidden ? 'Show password' : 'Hide password',
            icon: Icon(_hidden ? Icons.visibility : Icons.visibility_off),
            onPressed: () => setState(() => _hidden = !_hidden),
          ),
        ),
      );

  Widget _done(BuildContext context, _Done phase) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final done = phase.done;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(Space.lg),
            children: [
              Semantics(
                liveRegion: true,
                header: true,
                child: Text(
                  '${done.length} of ${_files.length} PDFs ready',
                  style: text.titleLarge?.copyWith(color: palette.text),
                ),
              ),
              const SizedBox(height: Space.xs),
              Text(
                [
                  if (phase.stopped) 'You stopped before the last one.',
                  if (done.isNotEmpty)
                    'Save them to keep them: they are deleted when you leave '
                        'this screen.',
                ].join(' '),
                style: text.bodyMedium?.copyWith(color: palette.textSecondary),
              ),
              const SizedBox(height: Space.md),
              for (final outcome in phase.outcomes)
                Card(
                  color: palette.surface,
                  margin: const EdgeInsets.only(bottom: Space.sm),
                  child: ListTile(
                    leading: switch (outcome) {
                      BatchDone() =>
                        Icon(Icons.check_circle_outline, color: palette.accent),
                      BatchUnchanged() => Icon(Icons.remove_circle_outline,
                          color: palette.textSecondary),
                      BatchFailed() =>
                        Icon(Icons.error_outline, color: palette.warning),
                    },
                    title: Text(outcome.input.name,
                        overflow: TextOverflow.ellipsis),
                    subtitle: Text(switch (outcome) {
                      BatchDone(:final input, :final result) =>
                        '${formatSize(input.size)} → '
                            '${formatSize(result.bytes)}',
                      BatchUnchanged() =>
                        'Already compact, so there is no new copy.',
                      BatchFailed(:final kind) => batchFailureReason(kind),
                    }),
                  ),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(Space.lg),
          child: Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: () {
                    _leave(phase);
                    setState(() => _phase = const _Choosing());
                  },
                  child: const Text('Back'),
                ),
              ),
              const SizedBox(width: Space.md),
              Expanded(
                child: FilledButton.icon(
                  onPressed:
                      done.isEmpty || _saving ? null : () => _saveAll(done),
                  icon: const Icon(Icons.folder_open),
                  label: const Text('Save to folder'),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _NameDialog extends StatefulWidget {
  const _NameDialog();

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  final _name = TextEditingController();

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _save() {
    final name = _name.text.trim();
    if (name.isNotEmpty) Navigator.of(context).pop(name);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('Save these steps'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('A password is never saved: you type it each time.'),
            const SizedBox(height: Space.md),
            TextField(
              controller: _name,
              autofocus: true,
              maxLength: 25,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => _save(),
              decoration: const InputDecoration(
                labelText: 'Name',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          TextButton(onPressed: _save, child: const Text('Save')),
        ],
      );
}
