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
import '../widgets/first_page.dart';
import '../widgets/jacket.dart';
import '../widgets/paper.dart';
import '../widgets/password_field.dart';
import '../widgets/screens.dart';
import '../widgets/tool_drawing.dart';
import '../widgets/tool_layouts.dart';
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
        "Can't be opened. It isn't a PDF, has a password or is too large.",
      BridgeErrorKind.unreadable => "The file couldn't be read.",
      BridgeErrorKind.timedOut => 'Took too long and was stopped.',
      BridgeErrorKind.storage => 'Not enough space on this phone.',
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

/// The steps as they are listed; they are done in the order of [BatchStep].
const _listed = [
  BatchStep.clean,
  BatchStep.compress,
  BatchStep.repair,
  BatchStep.rotate,
  BatchStep.protect,
];

extension on BatchStep {
  String get title => switch (this) {
        BatchStep.repair => 'Repair',
        BatchStep.clean => 'Remove hidden details',
        BatchStep.rotate => 'Rotate pages',
        BatchStep.compress => 'Compress',
        BatchStep.protect => 'Add password',
      };

  String get note => switch (this) {
        BatchStep.repair => 'Write damaged PDFs again',
        BatchStep.clean => 'Properties, comments, scripts and attached files. '
            'Links stay',
        BatchStep.rotate => 'Turn every page',
        BatchStep.compress => 'Make photos and scans smaller',
        BatchStep.protect => 'The same one for every PDF',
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
  const _Working(this.cancel, this.outcomes);
  final ViewerCancel cancel;

  /// Of the files that are finished.
  final List<BatchOutcome> outcomes;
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
  var _savedAll = false;
  final _password = TextEditingController();
  final _again = TextEditingController();

  /// Read once: `dispose` still needs it, and `ref` is gone by then.
  late final BatchRunner _runner;

  @override
  void initState() {
    super.initState();
    _runner = ref.read(batchRunnerProvider);
    _password.addListener(_typed);
    _again.addListener(_typed);
    _loadSaved();
  }

  void _typed() => setState(() {});

  @override
  void dispose() {
    _leave(_phase);
    for (final file in _files) {
      file.release();
    }
    _password.dispose();
    _again.dispose();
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

  Future<void> _loadSaved() async {
    try {
      final saved = await ref.read(savedBatchesProvider)?.all();
      if (mounted && saved != null) setState(() => _saved = saved);
    } on BridgeError {
      // Saved steps are a convenience: the tool works without them.
    }
  }

  Future<void> _saveSteps() async {
    final name = await showPaperSheet<String>(
      context,
      title: 'Save these steps',
      note: 'A password is never saved. You type it each time.',
      rule: false,
      children: (_) => const [_StepsName()],
    );
    if (name == null || !mounted) return;
    try {
      await ref.read(savedBatchesProvider)?.save(name, _plan);
    } on BridgeError {
      if (mounted) say(context, "Couldn't save these steps");
    }
    await _loadSaved();
  }

  Future<void> _deleteSteps(String name) async {
    try {
      await ref.read(savedBatchesProvider)?.delete(name);
    } on BridgeError {
      if (mounted) say(context, "Couldn't delete these steps");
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
    if (pickedSeveralMessage(picked) case final message?) say(context, message);
  }

  bool get _ready =>
      _files.isNotEmpty &&
      _plan.steps.isNotEmpty &&
      (!_plan.steps.contains(BatchStep.protect) ||
          NewPassword.ready(_password, _again));

  Future<void> _run() async {
    FocusScope.of(context).unfocus();
    final cancel = ViewerCancel();
    setState(() {
      _phase = _Working(cancel, const []);
      _savedAll = false;
    });
    final ended = <BatchOutcome>[];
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
      onEnd: (outcome) {
        ended.add(outcome);
        if (mounted) setState(() => _phase = _Working(cancel, [...ended]));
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
        _again.clear();
      }
    });
  }

  Future<bool> _saveAll(List<BatchDone> done) async {
    if (_saving || done.isEmpty) return false;
    setState(() => _saving = true);
    String? message;
    try {
      final saved = await _runner.saveAll([
        for (final one in done)
          (file: one.result, name: batchFileName(one.input.name)),
      ]);
      if (saved != null && mounted) {
        _savedAll = true;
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
          'Check there is space on the phone, then try again.';
    } on PlatformException {
      message = saveFailedMessage;
    }
    if (!mounted) return false;
    setState(() => _saving = false);
    if (message != null) say(context, message);
    return _savedAll;
  }

  @override
  Widget build(BuildContext context) => switch (_phase) {
        _Choosing() => _files.isEmpty
            ? ToolStart(
                title: 'Several PDFs at once',
                message: 'Do the same to up to $maxBatchFiles PDFs, and save '
                    'the copies together.',
                drawing: ToolDrawing.merge,
                action: JacketAction('Choose PDFs', _picking ? null : _add),
              )
            : _choosing(context),
        final _Working working => _working(working),
        final _Done done => _done(done),
      };

  String _nameOf(int index) =>
      paperName(_files[index].name ?? 'PDF ${index + 1}');

  Widget _choosing(BuildContext context) {
    final canSave = ref.watch(savedBatchesProvider) != null;
    final count = _files.length;
    return SheetScreen(
      title: 'Several PDFs at once',
      actions: [
        if (canSave)
          LinkButton(
            'Save steps',
            onPressed: _plan.steps.isEmpty ? null : _saveSteps,
          ),
      ],
      jacket: JacketBar(
        JacketAction(
          'Start with ${count == 1 ? '1 PDF' : '$count PDFs'}',
          _ready ? _run : null,
        ),
      ),
      children: [
        for (final (index, file) in _files.indexed)
          FileRow(
            key: ObjectKey(file),
            path: file.path,
            name: _nameOf(index),
            size: formatSize(file.size),
            trailing: [
              IconButton(
                tooltip: 'Remove ${_nameOf(index)}',
                icon: const Icon(Icons.close),
                onPressed: () =>
                    setState(() => _files.removeAt(index).release()),
              ),
            ],
          ),
        LinkButton(
          'Add PDFs',
          onPressed: _picking || count >= maxBatchFiles ? null : _add,
          alignment: Alignment.centerLeft,
        ),
        if (_saved.isNotEmpty) ...[
          const SectionLabel('Saved steps'),
          for (final MapEntry(key: name, value: plan) in _saved.entries)
            PaperRow(
              title: name,
              link: 'Use',
              onTap: () => setState(() => _plan = plan),
              trailing: [
                IconButton(
                  tooltip: 'Delete $name',
                  icon: const Icon(Icons.close),
                  onPressed: () => _deleteSteps(name),
                ),
              ],
            ),
        ],
        const SectionLabel('Do this to each one'),
        for (final step in _listed) ..._step(step),
        const Hint('A digitally signed PDF is no longer signed in its copy.'),
      ],
    );
  }

  List<Widget> _step(BatchStep step) {
    final on = _plan.steps.contains(step);
    Widget under(Widget child) => Padding(
          padding: const EdgeInsets.symmetric(vertical: Space.lg),
          child: child,
        );
    return [
      TickRow(
        title: step.title,
        note: step.note,
        on: on,
        onChanged: (value) => setState(() {
          _plan = _plan.copyWith(
            steps:
                value ? {..._plan.steps, step} : _plan.steps.difference({step}),
          );
        }),
      ),
      if (on && step == BatchStep.rotate)
        under(
          CellBar(
            values: const [3, 2, 1],
            label: (turns) => const ['Right', '180°', 'Left'][turns - 1],
            chosen: _plan.quarterTurns,
            onChosen: (turns) => setState(
              () => _plan = _plan.copyWith(quarterTurns: turns),
            ),
          ),
        ),
      if (on && step == BatchStep.compress)
        under(
          CellBar(
            values: const [
              PdfCompressLevel.balanced,
              PdfCompressLevel.smallest,
            ],
            label: (level) =>
                level == PdfCompressLevel.balanced ? 'Balanced' : 'Smallest',
            chosen: _plan.level,
            onChosen: (level) =>
                setState(() => _plan = _plan.copyWith(level: level)),
          ),
        ),
      if (on && step == BatchStep.protect)
        under(NewPassword(password: _password, again: _again)),
    ];
  }

  Widget _working(_Working phase) {
    final ready = phase.outcomes.whereType<BatchDone>().length;
    final at = phase.outcomes.length;
    return PopScope(
      // Going back stops, and shows what is ready.
      canPop: false,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) phase.cancel.cancel();
      },
      child: SheetScreen(
        title: '$ready of ${_files.length} PDFs ready',
        leading: Leading.none,
        above: PlainBar('Stop', phase.cancel.cancel),
        children: [
          const ThickRule(),
          for (final (index, file) in _files.indexed)
            index < at
                ? _outcome(index, phase.outcomes[index])
                : _row(
                    index,
                    formatSize(file.size),
                    index == at ? 'Working' : 'Waiting',
                  ),
        ],
      ),
    );
  }

  Widget _row(int index, String note, String status, {bool bad = false}) =>
      FirstPage(
        _files[index].path,
        key: ObjectKey(_files[index]),
        width: PageSlot.width,
        builder: (context, page) => PaperRow(
          page: true,
          leading: PageSlot(
            aspectRatio: aspectOf(page),
            child: page == null ? null : PagePicture(page),
          ),
          title: _nameOf(index),
          maxLines: 2,
          note: note,
          trailing: [
            Padding(
              padding: const EdgeInsets.only(left: Space.sm),
              child: Text(
                status,
                style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      color: bad ? context.palette.danger : null,
                    ),
              ),
            ),
          ],
        ),
      );

  Widget _outcome(int index, BatchOutcome outcome) => switch (outcome) {
        BatchDone(:final input, :final result) => _row(
            index,
            'Was ${formatSize(input.size)}, now ${formatSize(result.bytes)}',
            'Ready',
          ),
        BatchUnchanged() => _row(
            index,
            'Already compact, so there is no new copy.',
            'No change',
          ),
        BatchFailed(:final kind) =>
          _row(index, batchFailureReason(kind), 'Skipped', bad: true),
      };

  Widget _done(_Done phase) {
    final done = phase.done;
    return AsksToLeave(
      saved: _savedAll || done.isEmpty,
      message: 'The new copies will be deleted. Your originals stay as they '
          'are.',
      save: () => _saveAll(done),
      child: SheetScreen(
        title: '${done.length} of ${_files.length} PDFs ready',
        leading: Leading.close,
        jacket: JacketBar(
          _savedAll
              ? JacketAction('Done', () => Navigator.of(context).pop())
              : JacketAction(
                  'Save to folder',
                  done.isEmpty || _saving ? null : () => _saveAll(done),
                ),
          second: JacketAction('Back', () {
            _leave(phase);
            setState(() => _phase = const _Choosing());
          }),
        ),
        children: [
          const ThickRule(),
          for (final (index, outcome) in phase.outcomes.indexed)
            _outcome(index, outcome),
          if (phase.stopped) const Hint('You stopped before the last one.'),
          if (done.isNotEmpty && !_savedAll)
            const Hint(
              'Save them now. They are deleted when you leave this screen.',
            ),
        ],
      ),
    );
  }
}

/// A name for the steps, and Save.
class _StepsName extends StatefulWidget {
  const _StepsName();

  @override
  State<_StepsName> createState() => _StepsNameState();
}

class _StepsNameState extends State<_StepsName> {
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
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _name,
            autofocus: true,
            maxLength: 25,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _save(),
            decoration: const InputDecoration(labelText: 'Name'),
          ),
          const SizedBox(height: Space.sm),
          OutlinedButton(onPressed: _save, child: const Text('Save')),
        ],
      );
}
