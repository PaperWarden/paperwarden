import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_picker.dart';
import '../documents/pdf_tools_backend.dart';
import '../documents/redaction_marks.dart';
import '../documents/viewer_backend.dart';
import '../src/rust/api/probe.dart';
import '../src/rust/api/transform.dart';
import '../widgets/file_picking.dart';
import '../widgets/jacket.dart';
import '../widgets/paper.dart';
import '../widgets/tool_drawing.dart';
import '../widgets/tool_layouts.dart';
import 'mark_words_screen.dart';
import 'papers_screen.dart' show placesLabel;
import 'pdf_tool_screen.dart' show pdfToolsBackendProvider;

export 'mark_words_screen.dart'
    show redactFailureReason, redactPageKey, tooManyBoxesMessage;

/// The name offered when saving: "Lease (redacted).pdf".
String redactedFileName(String? picked) {
  var stem = picked ?? 'Document';
  if (stem.toLowerCase().endsWith('.pdf')) {
    stem = stem.substring(0, stem.length - 4);
  }
  if (stem.trim().isEmpty) stem = 'Document';
  return '$stem (redacted).pdf';
}

const howRedactionWorksMessage = 'What is under a black box is removed from '
    'the new copy for good. Pages you mark become pictures, so their text '
    'can no longer be searched. The original does not change.';

const elsewhereMessage = 'Bookmarks, attached files and comments on other '
    'pages are kept. Check them with Hidden details if they could say the '
    'same.';

/// Blacks out words on any pages and makes a copy without them (roadmap
/// phase 9).
///
/// The boxes go to the isolated service. There, each marked page is drawn
/// by PDFium, the boxes are burnt into the picture, and qpdf puts the
/// picture in place of everything the page had; the result is written only
/// if PDFium finds no text left on those pages. Nothing is just covered up.
class RedactScreen extends ConsumerStatefulWidget {
  const RedactScreen({super.key});

  @override
  ConsumerState<RedactScreen> createState() => _RedactScreenState();
}

sealed class _Phase {
  const _Phase();
}

final class _Choosing extends _Phase {
  const _Choosing();
}

final class _Marking extends _Phase {
  const _Marking();
}

final class _Working extends _Phase {
  const _Working(this.cancel);
  final ViewerCancel cancel;
}

final class _Done extends _Phase {
  const _Done(this.result, this.boxes, this.pages);
  final ResultPdf result;
  final int boxes;
  final int pages;
}

final class _Failed extends _Phase {
  const _Failed(this.kind);
  final BridgeErrorKind kind;
}

class _RedactScreenState extends ConsumerState<RedactScreen> with PicksFile {
  _Phase _phase = const _Choosing();
  PickedPdf? _file;
  var _marks = RedactionMarks();

  /// Read once: `dispose` still needs it, and `ref` is gone by then.
  late final PdfToolsBackend _backend;

  @override
  void initState() {
    super.initState();
    _backend = ref.read(pdfToolsBackendProvider);
  }

  @override
  void dispose() {
    _leave(_phase);
    _file?.release();
    super.dispose();
  }

  /// Stops work or deletes the result of [phase], which is being left.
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

  Future<void> _pick() async {
    final file = await pickFile();
    if (file == null) return;
    _file?.release();
    _file = file;
    _marks = RedactionMarks();
    _go(const _Marking());
  }

  Future<void> _run() async {
    final file = _file;
    if (file == null || _marks.isEmpty) return;
    final boxes = _marks.count;
    final pages = _marks.pages.length;
    final cancel = ViewerCancel();
    setState(() => _phase = _Working(cancel));
    _Phase next;
    try {
      final result = await _backend.transform(
        file.path,
        pdfTransform(
          PdfTransformKind.redact,
          redaction: _marks.toRedaction(),
        ),
        cancel,
      );
      next = _Done(result, boxes, pages);
    } on BridgeError catch (error) {
      next = error.kind == BridgeErrorKind.cancelled
          ? const _Marking()
          : _Failed(error.kind);
    }
    if (!mounted) return _leave(next);
    setState(() => _phase = next);
  }

  @override
  Widget build(BuildContext context) => AsksBeforeLosing(
        edited: () => _phase is! _Done && !_marks.isEmpty,
        changes: _marks,
        message: 'The boxes you drew will be lost.',
        child: switch (_phase) {
          _Choosing() => ToolStart(
              title: 'Black out',
              message: howRedactionWorksMessage,
              drawing: ToolDrawing.blackOut,
              action: JacketAction('Choose PDF', picking ? null : _pick),
            ),
          _Marking() => MarkWordsScreen(
              key: ObjectKey(_marks),
              path: _file!.path,
              marks: _marks,
              action: (places) => JacketAction(
                places == 0 ? 'Black out' : 'Black out $places',
                places == 0 ? null : _run,
              ),
            ),
          _Working(:final cancel) => ToolWorking(
              tool: 'Black out words',
              status: 'Blacking out…',
              note: 'Each marked page is drawn again as a picture.',
              path: _file?.path,
              onCancel: cancel.cancel,
            ),
          _Done(:final result, :final boxes, :final pages) => ToolDone(
              tool: 'Black out words',
              title: 'Blacked out',
              result: result,
              name: redactedFileName(_file?.name),
              save: _backend.save,
              noteAs: 'Redact',
              facts: [
                ('Blacked out', placesLabel(boxes)),
                ('Now pictures', pages == 1 ? '1 page' : '$pages pages'),
                // They can repeat what was removed.
                ('Title and author', 'Removed'),
              ],
              more: const [Hint(elsewhereMessage)],
              onBack: () => _go(const _Marking()),
            ),
          _Failed(:final kind) => ToolStart(
              title: "Couldn't black out this PDF",
              message: redactFailureReason(kind),
              drawing: ToolDrawing.blackOut,
              failed: true,
              action: JacketAction('Back', () => _go(const _Marking())),
            ),
        },
      );
}
