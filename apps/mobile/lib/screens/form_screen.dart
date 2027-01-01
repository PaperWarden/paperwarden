import 'package:flutter/material.dart' hide FormField;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../documents/form_backend.dart';
import '../documents/privacy_backend.dart' show PdfHiddenData, PdfInspection;
import '../documents/viewer_backend.dart';
import '../library/library.dart' show paperName;
import '../src/rust/api/probe.dart';
import '../theme/tokens.dart';
import '../widgets/file_picking.dart';
import '../widgets/first_page.dart';
import '../widgets/jacket.dart';
import '../widgets/paper.dart';
import '../widgets/screens.dart';
import '../widgets/tool_drawing.dart';
import '../widgets/tool_layouts.dart';
import 'privacy_screen.dart' show privacyBackendProvider;

const readingFormTitle = 'Looking for form fields…';
const fillingFormTitle = 'Filling in the form…';

const noFieldsTitle = 'No fields to fill in';
const noFieldsMessage = 'This PDF has no form fields that can be filled in. '
    'It may be a picture of a form, or be locked by whoever made it.';

const formSignedMessage = 'This PDF is digitally signed. A filled-in copy is '
    'a new file, so it is no longer signed.';

const lettersMessage = 'Has a letter PaperWarden can\'t write in a form yet. '
    'Latin letters, numbers and common signs work.';

const formDoneLead = 'Look it over before you send it.';
const formDoneMessage = 'Totals or dates the form works out by itself are not '
    'worked out here.';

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
            'first with the Password tool.',
      BridgeErrorKind.invalidInput =>
        'There is too much text to write at once. Fill in part of the form, '
            'save it, then fill in the rest in the saved copy.',
      BridgeErrorKind.unreadable => "PaperWarden couldn't read this file.",
      BridgeErrorKind.timedOut => 'This took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this phone for the copy.",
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

class _FormScreenState extends ConsumerState<FormScreen> with PicksFile {
  _Phase _phase = const _Choosing();
  PickedPdf? _file;
  PdfInspection? _inspection;
  List<FormField> _fields = const [];

  /// The answers now, by field number; every field has one.
  final _answers = <int, String>{};
  final _texts = <int, TextEditingController>{};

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
    final file = await pickFile();
    if (file == null) return;
    _leave(_phase);
    _file?.release();
    _file = file;
    await _read(file);
  }

  Future<void> _read(PickedPdf file) async {
    final cancel = ViewerCancel();
    setState(() {
      _forgetFields();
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
      _phase = next;
    });
  }

  void _go(_Phase phase) {
    _leave(_phase);
    setState(() => _phase = phase);
  }

  /// Asks before typed answers are lost.
  Future<void> _close() async {
    final leave = await askOnPaper(
      context,
      title: 'Leave without saving?',
      message: 'What you filled in will be lost.',
      yes: 'Stay',
      no: 'Leave',
    );
    if (leave == false && mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) => PopScope(
        // Once there is a copy, leaving it is asked about there.
        canPop: _phase is _Done || _changed.isEmpty,
        onPopInvokedWithResult: (popped, _) {
          if (!popped && _phase is! _Done) _close();
        },
        child: switch (_phase) {
          _Choosing() => ToolStart(
              title: 'Fill in form',
              message: 'Fill in the fields of a PDF form and save a copy of '
                  'it.',
              drawing: ToolDrawing.fillInForm,
              action: JacketAction('Choose PDF', picking ? null : _pick),
            ),
          _Working(:final title, :final cancel) => ToolWorking(
              tool: 'Fill in form',
              status: title,
              path: _file?.path,
              onCancel: cancel.cancel,
            ),
          _Filling() => _filling(context),
          _Done(:final result) => ToolDone(
              tool: 'Fill in form',
              title: 'Your filled copy is ready',
              result: result,
              name: filledFileName(_file?.name),
              save: _backend.save,
              noteAs: 'Fill in form',
              more: const [Remark(formDoneLead, formDoneMessage)],
              onBack: () => _go(const _Filling()),
              backLabel: 'Change answers',
            ),
          _Failed(:final title, :final kind, :final back) => ToolStart(
              title: title,
              message: formFailureReason(kind),
              drawing: ToolDrawing.fillInForm,
              failed: true,
              action: JacketAction('Back', () => _go(back)),
            ),
        },
      );

  Widget _filling(BuildContext context) {
    final refusal = _inspection?.refusal;
    if (refusal != null || _fields.isEmpty) {
      return ToolStart(
        title: refusal == null ? noFieldsTitle : refusedTitle,
        message: refusal == null ? noFieldsMessage : refusalReason(refusal),
        drawing: ToolDrawing.fillInForm,
        failed: true,
        action: JacketAction('Choose another', picking ? null : _pick),
      );
    }
    final file = _file!;
    final signed =
        _inspection?.hidden.contains(PdfHiddenData.signature) ?? false;
    final severalPages = _fields.any((field) => field.page != _fields[0].page);
    final ready =
        _changed.isNotEmpty && _fields.every((field) => _error(field) == null);
    bool box(FormField field) => field.kind != FormFieldKind.check;
    return SheetScreen(
      title: 'Fill in form',
      jacket: JacketBar(
        JacketAction('Make filled copy', ready ? _fill : null),
      ),
      slivers: [
        SliverList.builder(
          itemCount: _fields.length,
          itemBuilder: (context, index) {
            final field = _fields[index];
            final before = index == 0 ? null : _fields[index - 1];
            final newPage =
                severalPages && (before == null || before.page != field.page);
            // Boxes under each other share their edges; a tick stands alone.
            final joined =
                box(field) && before != null && box(before) && !newPage;
            final answer = _field(field, index + 1);
            return Column(
              key: ValueKey(field.id),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (newPage)
                  SectionLabel('Page ${field.page}', rule: false)
                else if (before == null || box(field) && !box(before))
                  const SizedBox(height: Space.xl),
                joined ? JoinedFields.under(context, answer) : answer,
              ],
            );
          },
        ),
      ],
      children: [
        FileRow(
          path: file.path,
          name: paperName(file.name ?? 'PDF'),
          size: formatSize(file.size),
          onChange: picking ? null : _pick,
        ),
        if (signed) const Remark('Signed.', formSignedMessage),
      ],
    );
  }

  Widget _field(FormField field, int number) {
    final name = field.label.isEmpty ? 'Field $number' : field.label;
    final label = field.required_ ? '$name (required)' : name;
    void answer(String value) => setState(() => _answers[field.id] = value);
    final controller = _texts[field.id];
    if (field.kind == FormFieldKind.check) {
      return TickRow(
        title: label,
        on: _answers[field.id]!.isNotEmpty,
        onChanged: (on) => answer(on ? '1' : ''),
      );
    }
    if (controller == null) {
      final value = _answers[field.id]!;
      return DropdownButtonFormField<String>(
        isExpanded: true,
        initialValue: value,
        decoration: InputDecoration(labelText: label),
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
        errorText: _error(field),
        errorMaxLines: 3,
        suffixIcon: field.options.isEmpty
            ? null
            : PopupMenuButton<String>(
                tooltip: 'Options for $name',
                icon: const Icon(Icons.expand_more),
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
}
