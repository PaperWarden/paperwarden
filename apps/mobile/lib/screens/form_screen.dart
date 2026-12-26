import 'package:flutter/material.dart' hide FormField;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../documents/form_backend.dart';
import '../documents/privacy_backend.dart' show PdfHiddenData, PdfInspection;
import '../documents/viewer_backend.dart';
import '../library/library.dart';
import '../src/rust/api/probe.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/document_notices.dart';
import '../widgets/tool_status.dart';
import 'merge_screen.dart' show formatSize, saveFailedMessage, savedMessage;
import 'privacy_screen.dart' show privacyBackendProvider;
import 'viewer_screen.dart';

const readingFormTitle = 'Looking for form fields…';
const fillingFormTitle = 'Filling in the form…';

const noFieldsTitle = 'No fields to fill in';
const noFieldsMessage = 'This PDF has no form fields that can be filled in. '
    'It may be a picture of a form, or be locked by whoever made it.';

const formSignedMessage = 'This PDF is digitally signed. A filled-in copy is '
    'a new file, so it is no longer signed.';

const lettersMessage = 'Has a letter PaperWarden can\'t write in a form yet. '
    'Latin letters, numbers and common signs work.';

const formDoneMessage = 'Look the copy over before you send it. Totals or '
    'dates the form works out by itself are not worked out here.';

/// The name offered when saving: "Report (filled in).pdf".
String filledFileName(String? picked) {
  var stem = picked ?? 'Form';
  if (stem.toLowerCase().endsWith('.pdf')) {
    stem = stem.substring(0, stem.length - 4);
  }
  if (stem.trim().isEmpty) stem = 'Form';
  return '$stem (filled in).pdf';
}

/// Why reading or filling did not finish, in the user's words.
String formFailureReason(BridgeErrorKind kind) => switch (kind) {
      BridgeErrorKind.refused =>
        "This file isn't a PDF PaperWarden can open, is protected by a "
            'password, or is too large. If it has a password, remove it '
            'first with Remove password.',
      BridgeErrorKind.invalidInput =>
        'There is too much text to write at once. Fill in part of the form, '
            'save it, then fill in the rest in the saved copy.',
      BridgeErrorKind.unreadable => "PaperWarden couldn't read this file.",
      BridgeErrorKind.timedOut => 'This took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this device for the copy.",
      _ => 'Something went wrong. Your file was not changed.',
    };

/// Fills in a PDF's own form fields (roadmap phase 10).
///
/// The fields are listed in reading order as an ordinary form, which works
/// with a screen reader and at any text size. qpdf reads them and writes the
/// answers in the isolated service; only answers that changed are written.
class FormScreen extends ConsumerStatefulWidget {
  const FormScreen({super.key});

  @override
  ConsumerState<FormScreen> createState() => _FormScreenState();
}

sealed class _Phase {
  const _Phase();
}

final class _Choosing extends _Phase {
  const _Choosing();
}

final class _Working extends _Phase {
  const _Working(this.title, this.cancel);
  final String title;
  final ViewerCancel cancel;
}

final class _Filling extends _Phase {
  const _Filling();
}

final class _Done extends _Phase {
  const _Done(this.result);
  final ResultPdf result;
}

final class _Failed extends _Phase {
  const _Failed(this.title, this.kind, this.back);
  final String title;
  final BridgeErrorKind kind;

  /// Where Back goes.
  final _Phase back;
}

class _FormScreenState extends ConsumerState<FormScreen> {
  _Phase _phase = const _Choosing();
  PickedPdf? _file;
  PdfInspection? _inspection;
  List<FormField> _fields = const [];

  /// The answers now, by field number; every field has one.
  final _answers = <int, String>{};
  final _texts = <int, TextEditingController>{};
  var _picking = false;
  var _saving = false;
  var _saved = false;

  /// Read once: `dispose` still needs it, and `ref` is gone by then.
  late final FormBackend _backend;

  @override
  void initState() {
    super.initState();
    _backend = ref.read(formBackendProvider);
  }

  @override
  void dispose() {
    _leave(_phase);
    _file?.release();
    _forgetFields();
    super.dispose();
  }

  void _forgetFields() {
    for (final text in _texts.values) {
      text.dispose();
    }
    _texts.clear();
    _answers.clear();
    _fields = const [];
  }

  /// Stops work or deletes the copy of [phase], which is being left.
  void _leave(_Phase phase) {
    switch (phase) {
      case _Working(:final cancel):
        cancel.cancel();
      case _Done(:final result):
        _backend.discard(result);
      default:
        break;
    }
  }

  void _show(String message) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  Map<int, String> get _changed => {
        for (final field in _fields)
          if (_answers[field.id] != field.value) field.id: _answers[field.id]!,
      };

  /// What is wrong with the answer to [field], if anything.
  String? _error(FormField field) {
    final answer = _answers[field.id]!;
    // The form's own value is left as it is.
    if (answer == field.value) return null;
    return _backend.canWrite(answer) ? null : lettersMessage;
  }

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
        _file?.release();
        _file = result;
        await _read(result);
      case PickCancelled():
        break;
      case PickFailed(:final reason):
        _show(pickFailureMessage(reason));
    }
  }

  Future<void> _read(PickedPdf file) async {
    final cancel = ViewerCancel();
    setState(() {
      _forgetFields();
      _saved = false;
      _phase = _Working(readingFormTitle, cancel);
    });
    _Phase next;
    var fields = const <FormField>[];
    PdfInspection? inspection;
    try {
      inspection =
          await ref.read(privacyBackendProvider).inspect(file.path, cancel);
      if (inspection.refusal == null) {
        fields = await _backend.read(file.path, cancel);
      }
      next = const _Filling();
    } on BridgeError catch (error) {
      next = error.kind == BridgeErrorKind.cancelled
          ? const _Choosing()
          : _Failed("Couldn't read this form", error.kind, const _Choosing());
    }
    if (!mounted || !identical(_file, file)) return;
    setState(() {
      _inspection = inspection;
      _fields = fields;
      for (final field in fields) {
        _answers[field.id] = field.value;
        if (field.kind == FormFieldKind.text || field.editable) {
          _texts[field.id] = TextEditingController(text: field.value);
        }
      }
      _phase = next;
    });
  }

  Future<void> _fill() async {
    final file = _file;
    if (file == null) return;
    FocusScope.of(context).unfocus();
    final cancel = ViewerCancel();
    setState(() => _phase = _Working(fillingFormTitle, cancel));
    _Phase next;
    try {
      next = _Done(await _backend.fill(file.path, _changed, cancel));
    } on BridgeError catch (error) {
      next = error.kind == BridgeErrorKind.cancelled
          ? const _Filling()
          : _Failed(
              "Couldn't fill in this form",
              error.kind,
              const _Filling(),
            );
    }
    if (!mounted) {
      _leave(next);
      return;
    }
    setState(() {
      _saved = false;
      _phase = next;
    });
  }

  Future<void> _save(ResultPdf result) async {
    setState(() => _saving = true);
    String? message;
    final name = filledFileName(_file?.name);
    try {
      if (await _backend.save(result, name)) {
        message = savedMessage;
        _saved = true;
        noteSaved(ref, 'Fill in form', name);
      }
    } on PlatformException {
      message = saveFailedMessage;
    }
    if (!mounted) return;
    setState(() => _saving = false);
    if (message != null) _show(message);
  }

  void _go(_Phase phase) {
    _leave(_phase);
    setState(() => _phase = phase);
  }

  /// Asks before typed answers are lost.
  Future<void> _close() async {
    final leave = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('Leave without saving?'),
        content: const Text('What you filled in will be lost.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialog).pop(false),
            child: const Text('Stay'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialog).pop(true),
            child: const Text('Leave'),
          ),
        ],
      ),
    );
    if ((leave ?? false) && mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final phase = _phase;
    return PopScope(
      canPop: _saved || _changed.isEmpty,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _close();
      },
      child: Scaffold(
        backgroundColor: palette.background,
        appBar: AppBar(title: const Text('Fill in form')),
        body: SafeArea(
          child: switch (phase) {
            _Choosing() => _choosing(context),
            _Working(:final title, :final cancel) => ToolStatus(
                busy: true,
                title: title,
                action: TextButton(
                  style: TextButton.styleFrom(foregroundColor: palette.text),
                  onPressed: cancel.cancel,
                  child: const Text('Cancel'),
                ),
              ),
            _Filling() => _filling(context),
            _Done(:final result) => _done(context, result),
            _Failed(:final title, :final kind, :final back) => ToolStatus(
                icon: Icons.error_outline,
                title: title,
                body: formFailureReason(kind),
                action: OutlinedButton(
                  onPressed: () => _go(back),
                  child: const Text('Back'),
                ),
              ),
          },
        ),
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
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(Space.lg),
            children: [
              Text(
                'Choose a PDF with form fields. Its fields are listed here to '
                'fill in, and saved in a copy; the original is not changed.',
                style: Theme.of(context)
                    .textTheme
                    .bodyMedium
                    ?.copyWith(color: palette.textSecondary),
              ),
              const SizedBox(height: Space.xl),
              Icon(Icons.edit_note, size: 48, color: palette.textSecondary),
            ],
          ),
        ),
        _buttons([_chooseButton(label: 'Choose PDF')]),
      ],
    );
  }

  Widget _filling(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final refusal = _inspection?.refusal;
    if (refusal != null || _fields.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: refusal != null
                ? ListView(
                    padding: const EdgeInsets.all(Space.lg),
                    children: [DocumentRefusal(refusal)],
                  )
                : const ToolStatus(
                    icon: Icons.edit_off_outlined,
                    title: noFieldsTitle,
                    body: noFieldsMessage,
                  ),
          ),
          _buttons([_chooseButton(label: 'Choose another PDF')]),
        ],
      );
    }
    final signed =
        _inspection?.hidden.contains(PdfHiddenData.signature) ?? false;
    final severalPages = _fields.any((field) => field.page != _fields[0].page);
    final ready =
        _changed.isNotEmpty && _fields.every((field) => _error(field) == null);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.all(Space.lg),
            itemCount: _fields.length + 1,
            itemBuilder: (context, index) {
              if (index == 0) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      _file?.name ?? 'PDF',
                      style: text.titleMedium?.copyWith(color: palette.text),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (signed) ...[
                      const SizedBox(height: Space.sm),
                      Text(
                        formSignedMessage,
                        style: text.bodyMedium
                            ?.copyWith(color: palette.textSecondary),
                      ),
                    ],
                    const SizedBox(height: Space.lg),
                  ],
                );
              }
              final at = index - 1;
              final field = _fields[at];
              final newPage = severalPages &&
                  (at == 0 || _fields[at - 1].page != field.page);
              return Column(
                key: ValueKey(field.id),
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (newPage)
                    Padding(
                      padding: const EdgeInsets.only(bottom: Space.md),
                      child: Semantics(
                        header: true,
                        child: Text(
                          'Page ${field.page}',
                          style: text.labelLarge?.copyWith(color: palette.text),
                        ),
                      ),
                    ),
                  _field(field, at + 1),
                  const SizedBox(height: Space.lg),
                ],
              );
            },
          ),
        ),
        _buttons([
          _chooseButton(label: 'Change'),
          FilledButton.icon(
            onPressed: ready ? _fill : null,
            icon: const Icon(Icons.edit_note),
            label: const Text('Fill in'),
          ),
        ]),
      ],
    );
  }

  Widget _field(FormField field, int number) {
    final name = field.label.isEmpty ? 'Field $number' : field.label;
    final label = field.required_ ? '$name (required)' : name;
    void answer(String value) => setState(() => _answers[field.id] = value);
    final controller = _texts[field.id];
    if (field.kind == FormFieldKind.check) {
      return CheckboxListTile(
        contentPadding: EdgeInsets.zero,
        controlAffinity: ListTileControlAffinity.leading,
        title: Text(label),
        value: _answers[field.id]!.isNotEmpty,
        onChanged: (on) => answer((on ?? false) ? '1' : ''),
      );
    }
    if (controller == null) {
      final value = _answers[field.id]!;
      return DropdownButtonFormField<String>(
        isExpanded: true,
        initialValue: value,
        decoration: InputDecoration(
          labelText: label,
          border: const OutlineInputBorder(),
        ),
        items: [
          const DropdownMenuItem(value: '', child: Text('None')),
          for (final option in {
            if (value.isNotEmpty) value,
            if (field.value.isNotEmpty) field.value,
            ...field.options,
          })
            DropdownMenuItem(
              value: option,
              child: Text(option, overflow: TextOverflow.ellipsis),
            ),
        ],
        onChanged: (value) => answer(value ?? ''),
      );
    }
    return TextField(
      controller: controller,
      minLines: 1,
      maxLines: field.multiline ? 6 : 1,
      maxLength: field.maxChars > 0 ? field.maxChars : null,
      inputFormatters: [
        LengthLimitingTextInputFormatter(maxAnswerCharacters),
      ],
      keyboardType:
          field.multiline ? TextInputType.multiline : TextInputType.text,
      textInputAction:
          field.multiline ? TextInputAction.newline : TextInputAction.next,
      // Answers can be personal: the keyboard must not learn them.
      enableIMEPersonalizedLearning: false,
      onChanged: answer,
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
        errorText: _error(field),
        errorMaxLines: 3,
        suffixIcon: field.options.isEmpty
            ? null
            : PopupMenuButton<String>(
                tooltip: 'Options for $name',
                icon: const Icon(Icons.arrow_drop_down),
                itemBuilder: (_) => [
                  for (final option in field.options)
                    PopupMenuItem(value: option, child: Text(option)),
                ],
                onSelected: (option) {
                  controller.text = option;
                  answer(option);
                },
              ),
      ),
    );
  }

  Widget _done(BuildContext context, ResultPdf result) {
    final palette = context.palette;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ToolStatus(
            icon: Icons.check_circle_outline,
            title: 'Your filled-in copy is ready (${formatSize(result.bytes)})',
            body: formDoneMessage,
            action: Wrap(
              alignment: WrapAlignment.center,
              spacing: Space.sm,
              children: [
                TextButton.icon(
                  style: TextButton.styleFrom(foregroundColor: palette.text),
                  onPressed: () => _go(const _Filling()),
                  icon: const Icon(Icons.edit_outlined),
                  label: const Text('Change answers'),
                ),
              ],
            ),
          ),
        ),
        _buttons([
          OutlinedButton.icon(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => ViewerScreen(
                  path: result.path,
                  name: filledFileName(_file?.name),
                ),
              ),
            ),
            icon: const Icon(Icons.visibility_outlined),
            label: const Text('View'),
          ),
          FilledButton.icon(
            onPressed: _saving ? null : () => _save(result),
            icon: const Icon(Icons.save_alt),
            label: const Text('Save'),
          ),
        ]),
      ],
    );
  }
}
