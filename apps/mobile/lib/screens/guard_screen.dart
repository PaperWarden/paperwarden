import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/pdf_tools_backend.dart';
import '../documents/privacy_backend.dart';
import '../documents/redaction_marks.dart';
import '../documents/viewer_backend.dart';
import '../library/library.dart';
import '../src/rust/api/probe.dart';
import '../src/rust/api/transform.dart';
import '../theme/tokens.dart';
import '../widgets/first_page.dart';
import '../widgets/jacket.dart';
import '../widgets/paper.dart';
import '../widgets/password_field.dart';
import '../widgets/screens.dart';
import '../widgets/tool_drawing.dart';
import '../widgets/tool_layouts.dart';
import 'mark_words_screen.dart';
import 'papers_screen.dart' show placesLabel;
import 'pdf_tool_screen.dart' show pdfToolsBackendProvider;
import 'privacy_screen.dart';

/// Opens Put on guard for the private copy at [path], which must stay until
/// this completes. [locked] says that the original has a password.
Future<void> openGuard(
  BuildContext context, {
  required String path,
  required String name,
  bool locked = false,
}) =>
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => GuardScreen(path: path, name: name, locked: locked),
      ),
    );

/// The name offered when saving: "Lease (on guard).pdf".
String guardedFileName(String name) => '${paperName(name)} (on guard).pdf';

/// What a guarded copy leaves out besides the pages: everything hidden but
/// links, which are often what the document is for.
const guardedParts = {
  PrivacyPart.metadata,
  PrivacyPart.comments,
  PrivacyPart.attachments,
  PrivacyPart.active,
};

/// Makes a protected copy of a paper: words blacked out, hidden details
/// removed, a password added, as the user ticks them.
///
/// Each is the same transform its own tool runs, one after another in the
/// isolated service; the password comes last, because nothing can look into
/// the copy after it. What a step leaves for the next is deleted at once.
class GuardScreen extends ConsumerStatefulWidget {
  const GuardScreen({
    super.key,
    required this.path,
    required this.name,
    this.locked = false,
  });

  final String path;
  final String name;
  final bool locked;

  @override
  ConsumerState<GuardScreen> createState() => _GuardScreenState();
}

sealed class _Phase {
  const _Phase();
}

final class _Choosing extends _Phase {
  const _Choosing();
}

final class _Working extends _Phase {
  const _Working(this.status, this.step, this.steps, this.cancel);
  final String status;
  final int step;
  final int steps;
  final ViewerCancel cancel;
}

final class _Done extends _Phase {
  const _Done(this.result, this.done, this.left);
  final ResultPdf result;
  final Protection done;

  /// Hidden details that are still there; null if the copy could not be
  /// checked.
  final List<PrivacyPart>? left;
}

final class _Failed extends _Phase {
  const _Failed(this.kind);
  final BridgeErrorKind kind;
}

class _GuardScreenState extends ConsumerState<GuardScreen> {
  _Phase _phase = const _Choosing();
  final _marks = RedactionMarks();
  var _blackOut = false;
  var _clean = true;
  late var _lock = widget.locked;

  /// Read once: `dispose` still needs them, and `ref` is gone by then.
  late final PdfToolsBackend _backend;
  late final PrivacyBackend _privacy;

  @override
  void initState() {
    super.initState();
    _backend = ref.read(pdfToolsBackendProvider);
    _privacy = ref.read(privacyBackendProvider);
  }

  @override
  void dispose() {
    _leave(_phase);
    super.dispose();
  }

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

  void _go(_Phase phase) {
    _leave(_phase);
    setState(() => _phase = phase);
  }

  Future<void> _mark() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (context) => MarkWordsScreen(
          path: widget.path,
          marks: _marks,
          action: (places) => JacketAction(
            places == 0 ? 'Done' : 'Done, ${placesLabel(places)}',
            () => Navigator.of(context).pop(),
          ),
        ),
      ),
    );
    if (mounted) setState(() => _blackOut = !_marks.isEmpty);
  }

  Future<void> _next() async {
    if (!_lock) return _run('');
    final password = await Navigator.of(context).push(
      MaterialPageRoute<String>(builder: (_) => const _PasswordScreen()),
    );
    if (password != null && mounted) await _run(password);
  }

  Future<void> _run(String password) async {
    final cancel = ViewerCancel();
    final blackOut = _blackOut && !_marks.isEmpty;
    final clean = _clean;
    final lock = password.isNotEmpty;
    final steps = [blackOut, clean, lock].where((on) => on).length;
    var step = 0;
    ResultPdf? result;
    List<PrivacyPart>? left = const [];
    Future<void> apply(String status, PdfTransform transform) async {
      if (!mounted) throw const _Gone();
      setState(() => _phase = _Working(status, step++, steps, cancel));
      final before = result;
      result = await _backend.transform(
        before?.path ?? widget.path,
        transform,
        cancel,
      );
      if (before != null) _backend.discard(before);
    }

    _Phase next;
    try {
      if (blackOut) {
        await apply(
          'Blacking out words…',
          pdfTransform(
            PdfTransformKind.redact,
            redaction: _marks.toRedaction(),
          ),
        );
      }
      if (clean) {
        await apply(
          'Removing hidden details…',
          pdfTransform(
            PdfTransformKind.sanitize,
            clean: cleanOf(guardedParts),
          ),
        );
        left = await _stillThere(result!, cancel);
      }
      if (lock) {
        await apply(
          'Adding the password…',
          pdfTransform(
            PdfTransformKind.encrypt,
            password: password,
            // Whoever can open it may also print and change it.
            ownerPassword: password,
          ),
        );
      }
      next = _Done(
        result!,
        (
          blackedOut: blackOut ? _marks.count : 0,
          cleaned: clean && left != null && left.isEmpty,
          locked: lock,
        ),
        left,
      );
    } on Object catch (error) {
      if (result case final unfinished?) _backend.discard(unfinished);
      if (error is _Gone) return;
      if (error is! BridgeError) rethrow;
      next = error.kind == BridgeErrorKind.cancelled
          ? const _Choosing()
          : _Failed(error.kind);
    }
    if (!mounted) return _leave(next);
    setState(() => _phase = next);
  }

  /// The copy is looked at again, so that it never says more was removed than
  /// was.
  Future<List<PrivacyPart>?> _stillThere(
    ResultPdf copy,
    ViewerCancel cancel,
  ) async {
    try {
      final after = await _privacy.inspect(copy.path, cancel);
      return [
        for (final part in foundParts(after))
          if (guardedParts.contains(part)) part,
      ];
    } on BridgeError catch (error) {
      if (error.kind == BridgeErrorKind.cancelled) rethrow;
      return null;
    }
  }

  @override
  Widget build(BuildContext context) => AsksBeforeLosing(
        edited: () => _phase is! _Done && !_marks.isEmpty,
        message: 'The boxes you drew will be lost.',
        child: switch (_phase) {
          _Choosing() => _choosing(context),
          _Working(:final status, :final step, :final steps, :final cancel) =>
            ToolWorking(
              tool: 'Put on guard',
              status: status,
              path: widget.path,
              done: step,
              count: steps,
              onCancel: cancel.cancel,
            ),
          _Done(:final result, :final done, :final left) => ToolDone(
              tool: 'Put on guard',
              title: 'On guard',
              result: result,
              name: guardedFileName(widget.name),
              save: _backend.save,
              noteAs: 'Put on guard',
              source: LibrarySource.guarded,
              guarded: true,
              locked: done.locked,
              done: done,
              facts: [
                ('Blacked out', placesLabel(done.blackedOut)),
                (
                  'Hidden details',
                  left == null
                      ? 'Not checked'
                      : left.isNotEmpty
                          ? 'Partly removed'
                          : done.cleaned
                              ? 'Removed'
                              : 'Kept',
                ),
                ('Password', done.locked ? 'On' : 'Off'),
                ('Your original', 'Not changed'),
              ],
              more: [
                if (left == null)
                  const Remark(uncheckedTitle, uncheckedMessage)
                else if (left.isNotEmpty)
                  Remark(
                    'Still in the copy:',
                    '${[for (final part in left) part.title].join(', ')}. '
                        'Check it before you share it.',
                  ),
              ],
              onBack: () => _go(const _Choosing()),
              backLabel: 'Change the protection',
            ),
          _Failed(:final kind) => ToolStart(
              title: "Couldn't put this paper on guard",
              message: redactFailureReason(kind),
              drawing: ToolDrawing.password,
              failed: true,
              action: JacketAction('Back', () => _go(const _Choosing())),
            ),
        },
      );

  Widget _choosing(BuildContext context) {
    final places = _marks.count;
    final ready = (_blackOut && places > 0) || _clean || _lock;
    return StageScreen(
      title: 'Put on guard',
      height: 236,
      page: ExcludeSemantics(
        child: FirstPage(
          widget.path,
          width: 156,
          builder: (context, page) => DressedPage(
            width: 156,
            aspectRatio: aspectOf(page),
            child: page == null
                ? null
                : CustomPaint(
                    foregroundPainter:
                        _Boxes(_blackOut ? _marks.on(1) : const []),
                    child: PagePicture(page),
                  ),
          ),
        ),
      ),
      jacket: JacketBar(
        JacketAction(
          _lock ? 'Next: password' : 'Make protected copy',
          ready ? _next : null,
        ),
      ),
      children: [
        TickRow(
          title: 'Black out words',
          note: places == 0
              ? 'Names, numbers, signatures'
              : '${placesLabel(places)} chosen',
          on: _blackOut,
          onChanged: (on) =>
              on && places == 0 ? _mark() : setState(() => _blackOut = on),
          trailing: [
            if (places > 0) LinkButton('Change', onPressed: _mark),
          ],
        ),
        TickRow(
          title: 'Remove hidden details',
          note: 'Author, dates, comments, attached files',
          on: _clean,
          onChanged: (on) => setState(() => _clean = on),
        ),
        TickRow(
          title: 'Ask for a password',
          note: _lock || !widget.locked
              ? 'You choose it next'
              : 'The original has one. This copy would open without it.',
          on: _lock,
          onChanged: (on) => setState(() => _lock = on),
        ),
        Hint(
          [
            'You get a protected copy. The original does not change.',
            if (_blackOut)
              'Pages with black boxes become pictures, so nothing stays '
                  'underneath.',
          ].join(' '),
          top: 14,
        ),
        const SizedBox(height: Space.sm),
      ],
    );
  }
}

/// The screen closed while a copy was being made.
class _Gone implements Exception {
  const _Gone();
}

/// The black boxes on the small page.
class _Boxes extends CustomPainter {
  const _Boxes(this.boxes);

  final List<Rect> boxes;

  @override
  void paint(Canvas canvas, Size size) {
    for (final box in boxes) {
      canvas.drawRect(
        Rect.fromLTRB(
          box.left * size.width,
          box.top * size.height,
          box.right * size.width,
          box.bottom * size.height,
        ),
        Paint(),
      );
    }
  }

  @override
  bool shouldRepaint(_Boxes old) => old.boxes != boxes;
}

/// Asks for the copy's password and closes with it.
class _PasswordScreen extends StatefulWidget {
  const _PasswordScreen();

  @override
  State<_PasswordScreen> createState() => _PasswordScreenState();
}

class _PasswordScreenState extends State<_PasswordScreen> {
  final _password = TextEditingController();
  final _again = TextEditingController();

  @override
  void dispose() {
    _password.dispose();
    _again.dispose();
    super.dispose();
  }

  void _done() {
    if (NewPassword.ready(_password, _again)) {
      Navigator.of(context).pop(_password.text);
    }
  }

  @override
  Widget build(BuildContext context) => SheetScreen(
        title: 'Choose a password',
        jacket: ListenableBuilder(
          listenable: Listenable.merge([_password, _again]),
          builder: (context, _) => JacketBar(
            JacketAction(
              'Make protected copy',
              NewPassword.ready(_password, _again) ? _done : null,
            ),
          ),
        ),
        children: [
          const Text('Anyone opening the copy must type it.'),
          const SizedBox(height: Space.xl),
          NewPassword(
            password: _password,
            again: _again,
            autofocus: true,
            onSubmitted: _done,
          ),
        ],
      );
}
