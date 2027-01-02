import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../documents/privacy_backend.dart';
import '../documents/viewer_backend.dart';
import '../library/library.dart' show paperName;
import '../src/rust/api/document.dart';
import '../src/rust/api/probe.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/file_picking.dart';
import '../widgets/first_page.dart';
import '../widgets/jacket.dart';
import '../widgets/paper.dart';
import '../widgets/screens.dart';
import '../widgets/tool_drawing.dart';
import '../widgets/tool_layouts.dart';

/// The core that Hidden details uses. Tests override it.
final privacyBackendProvider = Provider<PrivacyBackend>(
  (ref) => CorePrivacyBackend(),
);

/// What a clean copy can leave out, as the user chooses it.
enum PrivacyPart {
  metadata('Properties', 'Who made it, with what app'),
  comments('Comments', 'Notes, with their authors'),
  attachments('Attached files', 'Stored inside the document'),
  active('Scripts and actions', 'Things that could run by themselves'),
  links('Links to websites', 'The text stays');

  const PrivacyPart(this.title, this.subtitle);

  final String title;
  final String subtitle;
}

/// Hidden data that is metadata.
const _metadata = {
  PdfHiddenData.properties,
  PdfHiddenData.xmpMetadata,
  PdfHiddenData.thumbnails,
  PdfHiddenData.applicationData,
};

/// Active content that is not a link or an attachment.
const _active = {
  DocumentNotice.scripts,
  DocumentNotice.launchActions,
  DocumentNotice.formSubmission,
  DocumentNotice.dataImport,
  DocumentNotice.otherDocuments,
  DocumentNotice.media,
  DocumentNotice.interactiveForms,
};

/// The parts [inspection] found, in the order shown.
List<PrivacyPart> foundParts(PdfInspection inspection) => [
      if (inspection.hidden.any(_metadata.contains)) PrivacyPart.metadata,
      if (inspection.hidden.contains(PdfHiddenData.comments))
        PrivacyPart.comments,
      if (inspection.active.contains(DocumentNotice.embeddedFiles))
        PrivacyPart.attachments,
      if (inspection.active.any(_active.contains)) PrivacyPart.active,
      if (inspection.active.contains(DocumentNotice.webLinks))
        PrivacyPart.links,
    ];

/// What a clean copy leaves out unless the user says otherwise: everything
/// but links, which are often what the document is for.
Set<PrivacyPart> defaultParts(Iterable<PrivacyPart> found) => {
      for (final part in found)
        if (part != PrivacyPart.links) part,
    };

/// The transform's choice for [parts].
PdfClean cleanOf(Set<PrivacyPart> parts) => PdfClean(
      metadata: parts.contains(PrivacyPart.metadata),
      active: parts.contains(PrivacyPart.active),
      attachments: parts.contains(PrivacyPart.attachments),
      links: parts.contains(PrivacyPart.links),
      comments: parts.contains(PrivacyPart.comments),
    );

/// One line per kind of metadata besides the properties themselves.
String hiddenItem(PdfHiddenData kind) => switch (kind) {
      PdfHiddenData.xmpMetadata => 'More metadata, stored as XMP',
      PdfHiddenData.thumbnails =>
        'Small page pictures, which can show an older look',
      PdfHiddenData.applicationData => 'Data left by the app that edited it',
      _ => '',
    };

/// "1 earlier version is saved…", or null for none.
String? earlierVersionsMessage(int count) => switch (count) {
      0 => null,
      1 => '1 earlier version is saved inside this file, so text or images '
          'you changed may still be in it. A clean copy keeps only the '
          'latest version.',
      _ => '$count earlier versions are saved inside this file, so text or '
          'images you changed may still be in it. A clean copy keeps only '
          'the latest version.',
    };

const signedMessage = 'This PDF is digitally signed. A clean copy is a new '
    'file, so it is no longer signed.';

const nothingFoundTitle = 'Nothing hidden found';
const nothingFoundMessage = 'This PDF has no properties, comments, '
    'attached files, scripts or earlier versions. There is nothing to clean.';

/// Shown when the copy could not be looked at again.
const uncheckedTitle = "PaperWarden couldn't check the copy,";
const uncheckedMessage = "so it can't say what it removed.";

const inspectingTitle = 'Looking inside…';
const cleaningTitle = 'Making a clean copy…';

/// The name offered when saving: "Report (clean).pdf".
String cleanFileName(String? picked) {
  var stem = picked ?? 'Document';
  if (stem.toLowerCase().endsWith('.pdf')) {
    stem = stem.substring(0, stem.length - 4);
  }
  if (stem.trim().isEmpty) stem = 'Document';
  return '$stem (clean).pdf';
}

/// Why the check or the copy did not finish, in the user's words.
String privacyFailureReason(BridgeErrorKind kind) => switch (kind) {
      BridgeErrorKind.refused =>
        "This file isn't a PDF PaperWarden can open, is protected by a "
            'password, or is too large. If it has a password, remove it '
            'first with the Password tool.',
      BridgeErrorKind.unreadable => "PaperWarden couldn't read this file.",
      BridgeErrorKind.timedOut => 'This took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this phone for the copy.",
      _ => 'Something went wrong. Your file was not changed.',
    };

/// Hidden details (roadmap phase 7): shows what a PDF carries besides its
/// pages, then makes a copy without what the user chooses.
///
/// The check is PaperWarden's pre-check, in the app; the copy is qpdf in
/// the isolated service, checked again before it is shown. The picked file
/// is a private copy, released when another is picked or the screen closes.
class PrivacyScreen extends ConsumerStatefulWidget {
  const PrivacyScreen({super.key});

  @override
  ConsumerState<PrivacyScreen> createState() => _PrivacyScreenState();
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

final class _Report extends _Phase {
  const _Report(this.inspection);
  final PdfInspection inspection;
}

final class _Done extends _Phase {
  const _Done(this.before, this.chosen, this.result, this.after);
  final PdfInspection before;
  final Set<PrivacyPart> chosen;
  final ResultPdf result;

  /// The copy, checked again; null if that check failed.
  final PdfInspection? after;
}

final class _Failed extends _Phase {
  const _Failed(this.title, this.kind, this.back);
  final String title;
  final BridgeErrorKind kind;

  /// Where Back goes.
  final _Phase back;
}

class _PrivacyScreenState extends ConsumerState<PrivacyScreen> with PicksFile {
  _Phase _phase = const _Choosing();
  PickedPdf? _file;
  var _chosen = <PrivacyPart>{};

  /// Read once: `dispose` still needs it, and `ref` is gone by then.
  late final PrivacyBackend _backend;

  @override
  void initState() {
    super.initState();
    _backend = ref.read(privacyBackendProvider);
  }

  @override
  void dispose() {
    _leave(_phase);
    _file?.release();
    super.dispose();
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

  Future<void> _pick() async {
    final file = await pickFile();
    if (file == null) return;
    _leave(_phase);
    _file?.release();
    _file = file;
    await _inspect(file);
  }

  Future<void> _inspect(PickedPdf file) async {
    final cancel = ViewerCancel();
    setState(() => _phase = _Working(inspectingTitle, cancel));
    _Phase next;
    try {
      final inspection = await _backend.inspect(file.path, cancel);
      _chosen = defaultParts(foundParts(inspection));
      next = _Report(inspection);
    } on BridgeError catch (error) {
      next = error.kind == BridgeErrorKind.cancelled
          ? const _Choosing()
          : _Failed("Couldn't check this PDF", error.kind, const _Choosing());
    }
    if (!mounted || !identical(_file, file)) return;
    setState(() => _phase = next);
  }

  Future<void> _clean(PdfInspection before) async {
    final file = _file;
    if (file == null) return;
    final chosen = Set.of(_chosen);
    final cancel = ViewerCancel();
    setState(() => _phase = _Working(cleaningTitle, cancel));
    _Phase next;
    try {
      final result = await _backend.clean(file.path, cleanOf(chosen), cancel);
      PdfInspection? after;
      try {
        after = await _backend.inspect(result.path, cancel);
      } on BridgeError {
        after = null;
      }
      next = _Done(before, chosen, result, after);
    } on BridgeError catch (error) {
      next = error.kind == BridgeErrorKind.cancelled
          ? _Report(before)
          : _Failed("Couldn't make a clean copy", error.kind, _Report(before));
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
  Widget build(BuildContext context) => switch (_phase) {
        _Choosing() => ToolStart(
            title: 'Hidden details',
            message:
                'See who made a PDF, its comments, attached files, scripts '
                'and earlier versions. Then make a copy without them.',
            drawing: ToolDrawing.hiddenDetails,
            action: JacketAction('Choose PDF', picking ? null : _pick),
          ),
        _Working(:final title, :final cancel) => ToolWorking(
            tool: 'Hidden details',
            status: title,
            path: _file?.path,
            onCancel: cancel.cancel,
          ),
        _Report(:final inspection) => _report(context, inspection),
        final _Done done => _done(done),
        _Failed(:final title, :final kind, :final back) => ToolStart(
            title: title,
            message: privacyFailureReason(kind),
            drawing: ToolDrawing.hiddenDetails,
            failed: true,
            action: JacketAction('Back', () => _go(back)),
          ),
      };

  Widget _report(BuildContext context, PdfInspection inspection) {
    final file = _file!;
    final refusal = inspection.refusal;
    final found = foundParts(inspection);
    final versions = earlierVersionsMessage(inspection.earlierVersions);
    final row = FileRow(
      path: file.path,
      name: paperName(file.name ?? 'PDF'),
      size: formatSize(file.size),
      onChange: picking ? null : _pick,
    );
    if (refusal != null || (found.isEmpty && versions == null)) {
      return SheetScreen(
        title: refusal == null ? nothingFoundTitle : refusedTitle,
        jacket: JacketBar(
          JacketAction('Check another PDF', picking ? null : _pick),
        ),
        children: [
          row,
          const SizedBox(height: Space.xl),
          Semantics(
            liveRegion: true,
            child: Text(
              refusal == null ? nothingFoundMessage : refusalReason(refusal),
            ),
          ),
        ],
      );
    }
    return SheetScreen(
      title: 'Hidden details',
      jacket: JacketBar(
        JacketAction(
          'Make clean copy',
          _chosen.isNotEmpty || versions != null
              ? () => _clean(inspection)
              : null,
        ),
      ),
      children: [
        row,
        const SectionLabel('Leave out of the clean copy'),
        for (final part in found) _part(context, part, inspection),
        if (versions != null) Remark('Earlier versions.', versions),
        if (inspection.hidden.contains(PdfHiddenData.signature))
          const Remark('Signed.', signedMessage),
      ],
    );
  }

  /// A part to leave out, with what was found of it.
  Widget _part(
    BuildContext context,
    PrivacyPart part,
    PdfInspection inspection,
  ) {
    final palette = context.palette;
    final details = [
      if (part == PrivacyPart.metadata) ...[
        for (final property in inspection.properties)
          '${property.name}: ${property.value ?? '(cannot be shown)'}',
        for (final kind in inspection.hidden)
          if (hiddenItem(kind).isNotEmpty) hiddenItem(kind),
      ],
      if (part == PrivacyPart.active)
        for (final notice in inspection.active)
          if (_active.contains(notice)) notRunItem(notice),
    ];
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: palette.line)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TickRow(
            title: part.title,
            note: part.subtitle,
            on: _chosen.contains(part),
            onChanged: (on) => setState(
              () => on ? _chosen.add(part) : _chosen.remove(part),
            ),
            line: false,
          ),
          if (details.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(left: 42, bottom: Space.md),
              child: Text(
                details.join('\n'),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
        ],
      ),
    );
  }

  Widget _done(_Done done) {
    final after = done.after;
    final left = after == null ? const <PrivacyPart>[] : foundParts(after);
    // What was chosen but is still there: shown, never hidden.
    final failed = [
      for (final part in left)
        if (done.chosen.contains(part)) part.title,
    ];
    return ToolDone(
      tool: 'Hidden details',
      title: 'Your clean copy is ready',
      result: done.result,
      name: cleanFileName(_file?.name),
      save: _backend.save,
      noteAs: 'Privacy',
      facts: [
        if (after != null) ...[
          for (final part in foundParts(done.before))
            (
              part.title,
              !left.contains(part)
                  ? 'Removed'
                  : done.chosen.contains(part)
                      ? 'Still there'
                      : 'Kept',
            ),
          if (done.before.earlierVersions > 0)
            (
              'Earlier versions',
              after.earlierVersions == 0 ? 'Removed' : 'Still there',
            ),
        ],
      ],
      more: [
        if (after == null)
          const Remark(uncheckedTitle, uncheckedMessage)
        else if (failed.isNotEmpty)
          Remark(
            "Some of it couldn't be removed:",
            '${failed.join(', ')}. Check the copy before you share it.',
          ),
      ],
      onBack: () => _go(_Report(done.before)),
    );
  }
}
