import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../documents/privacy_backend.dart';
import '../documents/viewer_backend.dart';
import '../library/library.dart';
import '../src/rust/api/document.dart';
import '../src/rust/api/probe.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/document_notices.dart';
import '../widgets/tool_status.dart';
import 'merge_screen.dart' show formatSize, saveFailedMessage, savedMessage;
import 'viewer_screen.dart';

/// The core the Privacy tool uses. Tests override it.
final privacyBackendProvider = Provider<PrivacyBackend>(
  (ref) => CorePrivacyBackend(),
);

/// What a clean copy can leave out, as the user chooses it.
enum PrivacyPart {
  metadata(
    'Properties and metadata',
    'Who made it, with what app and when',
    Icons.badge_outlined,
  ),
  comments(
    'Comments and markups',
    'Notes and highlights, with the names of who made them',
    Icons.comment_outlined,
  ),
  attachments(
    'Attached files',
    'Files stored inside the document',
    Icons.attach_file,
  ),
  active(
    'Scripts and actions',
    'Things that could run or open by themselves',
    Icons.code,
  ),
  links(
    'Links to websites',
    'The text stays; it just stops being a link',
    Icons.link,
  );

  const PrivacyPart(this.title, this.subtitle, this.icon);

  final String title;
  final String subtitle;
  final IconData icon;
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
/// but comments and links, which are often what the document is for.
Set<PrivacyPart> defaultParts(Iterable<PrivacyPart> found) => {
      for (final part in found)
        if (part != PrivacyPart.comments && part != PrivacyPart.links) part,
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
    'attachments, scripts or earlier versions. There is nothing to clean.';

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
            'first with Remove password.',
      BridgeErrorKind.unreadable => "PaperWarden couldn't read this file.",
      BridgeErrorKind.timedOut => 'This took too long and was stopped.',
      BridgeErrorKind.storage =>
        "There isn't enough space on this device for the copy.",
      _ => 'Something went wrong. Your file was not changed.',
    };

/// The Privacy tool (roadmap phase 7): shows what a PDF carries besides its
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

class _PrivacyScreenState extends ConsumerState<PrivacyScreen> {
  _Phase _phase = const _Choosing();
  PickedPdf? _file;
  var _picking = false;
  var _saving = false;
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
        _file?.release();
        _file = result;
        await _inspect(result);
      case PickCancelled():
        break;
      case PickFailed(:final reason):
        _show(pickFailureMessage(reason));
    }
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

  Future<void> _save(ResultPdf result) async {
    setState(() => _saving = true);
    String? message;
    try {
      if (await _backend.save(result, cleanFileName(_file?.name))) {
        message = savedMessage;
        noteSaved(ref, 'Privacy', cleanFileName(_file?.name));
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
            name: cleanFileName(_file?.name),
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
      appBar: AppBar(title: const Text('Privacy')),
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
          _Report(:final inspection) => _report(context, inspection),
          _Done() => _done(context, phase),
          _Failed(:final title, :final kind, :final back) => ToolStatus(
              icon: Icons.error_outline,
              title: title,
              body: privacyFailureReason(kind),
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
                'Choose a PDF to see what it carries besides its pages: who '
                'made it, comments, attached files, scripts and earlier '
                'versions. Then make a clean copy without them; the original '
                'is not changed.',
                style: text.bodyMedium?.copyWith(color: palette.textSecondary),
              ),
              const SizedBox(height: Space.xl),
              Icon(Icons.privacy_tip_outlined,
                  size: 48, color: palette.textSecondary),
            ],
          ),
        ),
        _buttons([_chooseButton(label: 'Choose PDF')]),
      ],
    );
  }

  Widget _fileTitle(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final file = _file;
    if (file == null) return const SizedBox.shrink();
    return Card(
      color: palette.surface,
      margin: EdgeInsets.zero,
      child: ListTile(
        leading: const Icon(Icons.picture_as_pdf_outlined),
        title: Text(file.name ?? 'PDF',
            maxLines: 2, overflow: TextOverflow.ellipsis),
        subtitle: Text(
          formatSize(file.size),
          style: text.bodySmall?.copyWith(color: palette.textSecondary),
        ),
      ),
    );
  }

  Widget _report(BuildContext context, PdfInspection inspection) {
    final refusal = inspection.refusal;
    final found = foundParts(inspection);
    final versions = earlierVersionsMessage(inspection.earlierVersions);
    final signed = inspection.hidden.contains(PdfHiddenData.signature);
    final nothing = found.isEmpty && versions == null;
    final canClean = _chosen.isNotEmpty || versions != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(Space.lg),
            children: [
              _fileTitle(context),
              const SizedBox(height: Space.lg),
              if (refusal != null)
                DocumentRefusal(refusal)
              else if (nothing)
                _nothingFound(context)
              else ...[
                Semantics(
                  header: true,
                  liveRegion: true,
                  child: Text(
                    'Found in this PDF',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                const SizedBox(height: Space.xs),
                Text(
                  'Turn on what to leave out of the clean copy.',
                  style: Theme.of(context)
                      .textTheme
                      .bodyMedium
                      ?.copyWith(color: context.palette.textSecondary),
                ),
                const SizedBox(height: Space.md),
                for (final part in found) ...[
                  _partCard(context, part, inspection),
                  const SizedBox(height: Space.sm),
                ],
                if (versions != null) ...[
                  const SizedBox(height: Space.sm),
                  _note(context, Icons.history, versions),
                ],
                if (signed) ...[
                  const SizedBox(height: Space.sm),
                  _note(context, Icons.draw_outlined, signedMessage),
                ],
              ],
            ],
          ),
        ),
        _buttons([
          _chooseButton(label: 'Change'),
          if (refusal == null && !nothing)
            FilledButton.icon(
              onPressed: canClean ? () => _clean(inspection) : null,
              icon: const Icon(Icons.cleaning_services_outlined),
              label: const Text('Make clean copy'),
            ),
        ]),
      ],
    );
  }

  Widget _nothingFound(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    return Column(
      children: [
        const SizedBox(height: Space.lg),
        ExcludeSemantics(
          child: Icon(Icons.verified_user_outlined,
              size: 40, color: palette.accent),
        ),
        const SizedBox(height: Space.md),
        Semantics(
          liveRegion: true,
          child: Text(
            nothingFoundTitle,
            textAlign: TextAlign.center,
            style: text.titleMedium?.copyWith(color: palette.text),
          ),
        ),
        const SizedBox(height: Space.sm),
        Text(
          nothingFoundMessage,
          textAlign: TextAlign.center,
          style: text.bodyMedium?.copyWith(color: palette.textSecondary),
        ),
      ],
    );
  }

  Widget _partCard(
    BuildContext context,
    PrivacyPart part,
    PdfInspection inspection,
  ) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final small = text.bodySmall?.copyWith(color: palette.textSecondary);
    final details = <Widget>[
      if (part == PrivacyPart.metadata) ...[
        for (final property in inspection.properties)
          Text.rich(
            TextSpan(children: [
              TextSpan(
                text: '${property.name}: ',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              TextSpan(text: property.value ?? '(cannot be shown)'),
            ]),
            style: small,
          ),
        for (final kind in inspection.hidden)
          if (hiddenItem(kind).isNotEmpty)
            Text('• ${hiddenItem(kind)}', style: small),
      ],
      if (part == PrivacyPart.active)
        for (final notice in inspection.active)
          if (_active.contains(notice))
            Text('• ${notRunItem(notice)}', style: small),
    ];
    final on = _chosen.contains(part);
    return Card(
      color: palette.surface,
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: Space.xs),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SwitchListTile(
              secondary: Icon(part.icon),
              title: Text(part.title),
              subtitle: Text(part.subtitle),
              value: on,
              onChanged: (value) => setState(() {
                if (value) {
                  _chosen.add(part);
                } else {
                  _chosen.remove(part);
                }
              }),
            ),
            if (details.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(72, 0, Space.lg, Space.sm),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final detail in details) ...[
                      detail,
                      const SizedBox(height: 2),
                    ],
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _note(BuildContext context, IconData icon, String message) {
    final palette = context.palette;
    return Card(
      color: palette.surface,
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(Space.md),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ExcludeSemantics(child: Icon(icon, color: palette.warning)),
            const SizedBox(width: Space.md),
            Expanded(
              child: Text(
                message,
                style: Theme.of(context)
                    .textTheme
                    .bodyMedium
                    ?.copyWith(color: palette.textSecondary),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _done(BuildContext context, _Done done) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final after = done.after;
    final left = after == null ? null : foundParts(after);
    final removed = [
      for (final part in foundParts(done.before))
        if (left != null && !left.contains(part) && done.chosen.contains(part))
          part.title,
      if (done.before.earlierVersions > 0 &&
          after != null &&
          after.earlierVersions == 0)
        'Earlier versions',
    ];
    final kept = [
      if (left != null)
        for (final part in left)
          if (!done.chosen.contains(part)) part.title,
    ];
    // What was chosen but is still there: shown, never hidden.
    final failed = [
      if (left != null)
        for (final part in left)
          if (done.chosen.contains(part)) part.title,
    ];
    final body = text.bodyMedium?.copyWith(color: palette.textSecondary);
    return ListView(
      padding: const EdgeInsets.all(Space.lg),
      children: [
        Icon(Icons.check_circle_outline, size: 48, color: palette.accent),
        const SizedBox(height: Space.md),
        Semantics(
          liveRegion: true,
          child: Text(
            'Your clean copy is ready',
            textAlign: TextAlign.center,
            style: text.titleLarge?.copyWith(color: palette.text),
          ),
        ),
        const SizedBox(height: Space.xs),
        Text(
          '${formatSize(done.result.bytes)}. Save it to keep it: it is '
          'deleted when you leave this screen.',
          textAlign: TextAlign.center,
          style: body,
        ),
        const SizedBox(height: Space.lg),
        if (after == null)
          _note(context, Icons.help_outline,
              "PaperWarden couldn't check the copy, so it can't say what it removed.")
        else ...[
          if (removed.isNotEmpty) _summary(context, 'Removed', removed),
          if (kept.isNotEmpty) ...[
            const SizedBox(height: Space.sm),
            _summary(context, 'Kept, as you chose', kept),
          ],
          if (failed.isNotEmpty) ...[
            const SizedBox(height: Space.sm),
            _note(
              context,
              Icons.warning_amber_outlined,
              "Some of what you chose couldn't be removed: "
              '${failed.join(', ')}. Check the copy before you share it.',
            ),
          ],
        ],
        const SizedBox(height: Space.xl),
        FilledButton.icon(
          onPressed: _saving ? null : () => _save(done.result),
          icon: const Icon(Icons.save_alt),
          label: const Text('Save to device'),
        ),
        const SizedBox(height: Space.sm),
        OutlinedButton.icon(
          onPressed: () => _view(done.result),
          icon: const Icon(Icons.visibility_outlined),
          label: const Text('View'),
        ),
        const SizedBox(height: Space.sm),
        TextButton(
          style: TextButton.styleFrom(foregroundColor: palette.text),
          onPressed: () => _go(_Report(done.before)),
          child: const Text('Back'),
        ),
      ],
    );
  }

  Widget _summary(BuildContext context, String title, List<String> items) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    return MergeSemantics(
      child: Card(
        color: palette.surface,
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(Space.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title,
                  style: text.titleSmall?.copyWith(color: palette.text)),
              const SizedBox(height: Space.xs),
              for (final item in items)
                Text('• $item',
                    style: text.bodyMedium
                        ?.copyWith(color: palette.textSecondary)),
            ],
          ),
        ),
      ),
    );
  }
}
