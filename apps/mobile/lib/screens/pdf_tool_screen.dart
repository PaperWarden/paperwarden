import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_copy.dart';
import '../documents/document_picker.dart';
import '../documents/pdf_tools_backend.dart';
import '../documents/viewer_backend.dart';
import '../library/library.dart';
import '../src/rust/api/probe.dart';
import '../src/rust/api/transform.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/document_notices.dart';
import '../widgets/tool_status.dart';
import 'merge_screen.dart' show formatSize, saveFailedMessage, savedMessage;
import 'viewer_screen.dart';

/// The core the PDF tools use. Tests override it.
final pdfToolsBackendProvider = Provider<PdfToolsBackend>(
  (ref) => CorePdfToolsBackend(),
);

/// The single-file PDF tools. Each is one qpdf transform in the isolated
/// service.
enum PdfTool {
  compress(
    icon: Icons.compress,
    title: 'Compress',
    subtitle: 'Make PDFs smaller',
    action: 'Compress',
    busy: 'Compressing…',
    done: 'PDF compressed',
    suffix: 'compressed',
  ),
  rotate(
    icon: Icons.rotate_right,
    title: 'Rotate pages',
    subtitle: 'Turn all or some pages',
    action: 'Rotate',
    busy: 'Rotating…',
    done: 'Pages rotated',
    suffix: 'rotated',
  ),
  extract(
    icon: Icons.content_cut,
    title: 'Extract pages',
    subtitle: 'Keep a range of pages as a new PDF',
    action: 'Extract',
    busy: 'Extracting pages…',
    done: 'Pages extracted',
    suffix: 'pages',
  ),
  protect(
    icon: Icons.lock_outline,
    title: 'Add password',
    subtitle: 'Encrypt a PDF with a password',
    action: 'Add password',
    busy: 'Encrypting…',
    done: 'Password added',
    suffix: 'protected',
  ),
  unlock(
    icon: Icons.lock_open,
    title: 'Remove password',
    subtitle: 'Save an unprotected copy',
    action: 'Remove password',
    busy: 'Removing the password…',
    done: 'Password removed',
    suffix: 'unlocked',
  ),
  repair(
    icon: Icons.build_outlined,
    title: 'Repair PDF',
    subtitle: 'Rewrite a damaged PDF',
    action: 'Repair',
    busy: 'Repairing…',
    done: 'PDF rewritten',
    suffix: 'repaired',
  );

  const PdfTool({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.action,
    required this.busy,
    required this.done,
    required this.suffix,
  });

  final IconData icon;
  final String title;
  final String subtitle;

  /// The button that runs it.
  final String action;

  /// Shown while it runs.
  final String busy;

  /// Shown when it finished.
  final String done;

  /// Added to the file's name when saving.
  final String suffix;

  /// Whether it needs the page count, read by drawing page 1 first.
  bool get needsPages => this == rotate || this == extract;
}

/// The name offered when saving: "Report (rotated).pdf".
String resultFileName(String? picked, PdfTool tool) {
  var stem = picked ?? 'Document';
  if (stem.toLowerCase().endsWith('.pdf')) {
    stem = stem.substring(0, stem.length - 4);
  }
  if (stem.trim().isEmpty) stem = 'Document';
  return '$stem (${tool.suffix}).pdf';
}

/// Shown when the tool did not finish.
String toolFailedTitle(PdfTool tool) => switch (tool) {
      PdfTool.compress => "Couldn't compress this PDF",
      PdfTool.rotate => "Couldn't rotate this PDF",
      PdfTool.extract => "Couldn't extract these pages",
      PdfTool.protect => "Couldn't add a password",
      PdfTool.unlock => "Couldn't remove the password",
      PdfTool.repair => "Couldn't repair this PDF",
    };

/// Why the tool did not finish, in the user's words.
String toolFailureReason(PdfTool tool, BridgeErrorKind kind) =>
    switch ((tool, kind)) {
      (PdfTool.unlock, BridgeErrorKind.engineFailed) =>
        'The password may be wrong. Check it and try again. Your file was '
            'not changed.',
      (PdfTool.unlock, BridgeErrorKind.refused) =>
        "This file isn't a PDF PaperWarden can open, or it is too large.",
      (_, BridgeErrorKind.refused) =>
        "This file isn't a PDF PaperWarden can open, is protected by a "
            'password, or is too large. If it has a password, remove it '
            'first with Remove password.',
      (_, BridgeErrorKind.invalidInput) =>
        "Those pages aren't in this PDF. Check the page numbers.",
      (_, BridgeErrorKind.timedOut) => 'This took too long and was stopped.',
      (_, BridgeErrorKind.storage) =>
        "There isn't enough space on this device for the result.",
      _ => 'Something went wrong. Your file was not changed.',
    };

/// What Compress did, from the picked file's size to the result's: "Was 4.2
/// MB, now 1.1 MB: 74% smaller.", or null if the result is not smaller.
String? compressedSummary(int before, int after) {
  if (before <= 0 || after >= before) return null;
  final saved = ((before - after) * 100 / before).floor();
  final share = saved < 1 ? 'less than 1%' : '$saved%';
  return 'Was ${formatSize(before)}, now ${formatSize(after)}: $share '
      'smaller.';
}

/// Shown when Compress could not make the file smaller.
const notSmallerTitle = 'Already compact';
const notSmallerMessage =
    "PaperWarden couldn't make this PDF smaller: its images are already "
    'compressed, or it has none it can shrink. Keep your original.';

/// Shown when page 1 could not be drawn, so the page count is unknown.
const previewFailedMessage =
    "PaperWarden couldn't open this PDF. If it has a password, remove it "
    'first with Remove password.';

/// Runs one [PdfTool] on a PDF the user picks.
///
/// The picked file is a private copy (#89), released when another is picked
/// or the screen closes. The tool runs through the job runner: the file is
/// checked first, and qpdf runs in the isolated service. The result stays
/// app-private until the user saves it, and is deleted when the screen
/// closes.
class PdfToolScreen extends ConsumerStatefulWidget {
  const PdfToolScreen({super.key, required this.tool});

  final PdfTool tool;

  @override
  ConsumerState<PdfToolScreen> createState() => _PdfToolScreenState();
}

sealed class _Phase {
  const _Phase();
}

final class _Choosing extends _Phase {
  const _Choosing();
}

final class _Working extends _Phase {
  const _Working(this.cancel);
  final ViewerCancel cancel;
}

final class _Done extends _Phase {
  const _Done(this.result);
  final ResultPdf result;
}

final class _Failed extends _Phase {
  const _Failed(this.kind);
  final BridgeErrorKind kind;
}

class _PdfToolScreenState extends ConsumerState<PdfToolScreen> {
  _Phase _phase = const _Choosing();
  PickedPdf? _file;
  var _picking = false;
  var _saving = false;

  /// Page 1, drawn for the tools that need the page count.
  PageImage? _preview;
  ViewerCancel? _previewCancel;
  var _previewFailed = false;

  // Options.
  var _quarterTurns = 1;
  var _allPages = true;
  final _from = TextEditingController();
  final _to = TextEditingController();
  final _password = TextEditingController();
  final _confirm = TextEditingController();
  var _hidden = true;
  var _level = PdfCompressLevel.balanced;

  /// Read once: `dispose` still needs them, and `ref` is gone by then.
  late final PdfToolsBackend _backend;
  late final ViewerBackend _viewer;

  PdfTool get _tool => widget.tool;

  @override
  void initState() {
    super.initState();
    _backend = ref.read(pdfToolsBackendProvider);
    _viewer = ref.read(viewerBackendProvider);
    for (final field in [_from, _to, _password, _confirm]) {
      field.addListener(_changed);
    }
  }

  void _changed() => setState(() {});

  @override
  void dispose() {
    switch (_phase) {
      case _Working(:final cancel):
        cancel.cancel();
      case _Done(:final result):
        _backend.discard(result);
      default:
        break;
    }
    _clearPreview();
    _file?.release();
    for (final field in [_from, _to, _password, _confirm]) {
      field.dispose();
    }
    super.dispose();
  }

  void _clearPreview() {
    _previewCancel?.cancel();
    _previewCancel = null;
    _preview?.dispose();
    _preview = null;
    _previewFailed = false;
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
        setState(() {
          _clearPreview();
          _file?.release();
          _file = result;
          _from.clear();
          _to.clear();
          _password.clear();
          _confirm.clear();
          _allPages = true;
          _level = PdfCompressLevel.balanced;
        });
        if (_tool.needsPages) _loadPreview(result);
      case PickCancelled():
        break;
      case PickFailed(:final reason):
        _show(pickFailureMessage(reason));
    }
  }

  Future<void> _loadPreview(PickedPdf file) async {
    final cancel = ViewerCancel();
    _previewCancel = cancel;
    final ratio = MediaQuery.devicePixelRatioOf(context);
    try {
      final page = await _viewer.render(
        file.path,
        page: 0,
        maxWidth: (120 * ratio).round(),
        maxHeight: (160 * ratio).round(),
        cancel: cancel,
      );
      if (!mounted || !identical(_file, file) || cancel.isCancelled) {
        page.dispose();
        return;
      }
      setState(() {
        _preview = page;
        _previewCancel = null;
        if (_tool == PdfTool.extract) {
          _from.text = '1';
          _to.text = '${page.pageCount}';
        }
      });
    } on BridgeError {
      if (!mounted || !identical(_file, file) || cancel.isCancelled) return;
      setState(() {
        _previewFailed = true;
        _previewCancel = null;
      });
    }
  }

  int? get _pageCount => _preview?.pageCount;

  /// The page range typed in, or null if it isn't a valid one.
  (int, int)? get _range {
    final count = _pageCount;
    final from = int.tryParse(_from.text.trim());
    final to = int.tryParse(_to.text.trim());
    if (count == null || from == null || to == null) return null;
    if (from < 1 || to < from || to > count) return null;
    return (from, to);
  }

  bool get _ready {
    if (_file == null) return false;
    return switch (_tool) {
      PdfTool.compress => true,
      PdfTool.rotate => _pageCount != null && (_allPages || _range != null),
      PdfTool.extract => _range != null,
      PdfTool.protect =>
        _password.text.isNotEmpty && _password.text == _confirm.text,
      PdfTool.unlock => true,
      PdfTool.repair => true,
    };
  }

  PdfTransform _transform() {
    final range = _range;
    final some = _tool == PdfTool.extract || !_allPages;
    return PdfTransform(
      kind: switch (_tool) {
        PdfTool.compress => PdfTransformKind.compress,
        PdfTool.rotate => PdfTransformKind.rotate,
        PdfTool.extract => PdfTransformKind.extract,
        PdfTool.protect => PdfTransformKind.encrypt,
        PdfTool.unlock => PdfTransformKind.decrypt,
        PdfTool.repair => PdfTransformKind.rewrite,
      },
      quarterTurns: _tool == PdfTool.rotate ? _quarterTurns : 0,
      firstPage: some && range != null ? range.$1 : 1,
      lastPage: some && range != null ? range.$2 : null,
      password: _password.text,
      // The same password opens and owns the file: whoever can open it may
      // also print and change it.
      ownerPassword: _tool == PdfTool.protect ? _password.text : '',
      compressLevel: _level,
      clean: noClean,
      order: noOrder,
    );
  }

  Future<void> _run() async {
    final file = _file;
    if (file == null || !_ready) return;
    FocusScope.of(context).unfocus();
    final transform = _transform();
    final cancel = ViewerCancel();
    setState(() => _phase = _Working(cancel));
    _Phase next;
    try {
      next = _Done(await _backend.transform(file.path, transform, cancel));
    } on BridgeError catch (error) {
      next = error.kind == BridgeErrorKind.cancelled
          ? const _Choosing()
          : _Failed(error.kind);
    }
    if (!mounted) {
      if (next is _Done) _backend.discard(next.result);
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

  Future<void> _save(ResultPdf result) async {
    setState(() => _saving = true);
    String? message;
    try {
      final name = resultFileName(_file?.name, _tool);
      if (await _backend.save(result, name)) {
        message = savedMessage;
        noteSaved(ref, _tool.title, name);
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
            name: resultFileName(_file?.name, _tool),
          ),
        ),
      );

  void _again() {
    final phase = _phase;
    if (phase is _Done) _backend.discard(phase.result);
    setState(() => _phase = const _Choosing());
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final phase = _phase;
    return Scaffold(
      backgroundColor: palette.background,
      appBar: AppBar(title: Text(_tool.title)),
      body: SafeArea(
        child: switch (phase) {
          _Choosing() => _options(context),
          _Working(:final cancel) => ToolStatus(
              busy: true,
              title: _tool.busy,
              action: TextButton(
                style: TextButton.styleFrom(foregroundColor: palette.text),
                onPressed: cancel.cancel,
                child: const Text('Cancel'),
              ),
            ),
          _Done(:final result) => _result(context, result),
          _Failed(:final kind) => ToolStatus(
              icon: Icons.error_outline,
              title: toolFailedTitle(_tool),
              body: toolFailureReason(_tool, kind),
              action: OutlinedButton(
                onPressed: _again,
                child: const Text('Back'),
              ),
            ),
        },
      ),
    );
  }

  Widget _options(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final file = _file;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(Space.lg),
            children: [
              Text(
                _intro,
                style: text.bodyMedium?.copyWith(color: palette.textSecondary),
              ),
              const SizedBox(height: Space.lg),
              if (file == null)
                Icon(Icons.picture_as_pdf_outlined,
                    size: 48, color: palette.textSecondary)
              else ...[
                _fileCard(context, file),
                const SizedBox(height: Space.lg),
                ..._fields(context),
              ],
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(Space.lg),
          child: Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _picking ? null : _pick,
                  icon: const Icon(Icons.folder_open),
                  label: Text(file == null ? 'Choose PDF' : 'Change'),
                ),
              ),
              const SizedBox(width: Space.md),
              Expanded(
                child: FilledButton.icon(
                  onPressed: _ready ? _run : null,
                  icon: Icon(_tool.icon),
                  label: Text(_tool.action),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  String get _intro => switch (_tool) {
        PdfTool.compress =>
          'Choose a PDF. Photos and scans in it are made smaller; text and '
              'drawings stay exactly as they are. You get a new copy; the '
              'original is not changed.',
        PdfTool.rotate =>
          'Choose a PDF, how far to turn it, and which pages. You get a new '
              'copy; the original is not changed.',
        PdfTool.extract =>
          'Choose a PDF and the pages to keep. They are saved as a new PDF; '
              'the original is not changed.',
        PdfTool.protect =>
          'Choose a PDF and a password. The copy is encrypted with AES-256 '
              'and needs the password to open. PaperWarden cannot recover a '
              'forgotten password.',
        PdfTool.unlock =>
          "Choose a protected PDF and enter its password. You get a copy "
              'that opens without one.',
        PdfTool.repair =>
          'Choose a PDF that is damaged or will not open. PaperWarden reads '
              'it and writes it again, fixing what it can.',
      };

  Widget _fileCard(BuildContext context, PickedPdf file) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final preview = _preview;
    final count = _pageCount;
    final details = [
      formatSize(file.size),
      if (count != null) count == 1 ? '1 page' : '$count pages',
    ].join(' · ');
    return Card(
      color: palette.surface,
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(Space.md),
        child: Row(
          children: [
            if (_tool.needsPages)
              SizedBox(
                width: 60,
                height: 80,
                child: preview != null
                    ? ExcludeSemantics(
                        child: Center(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              border: Border.all(color: palette.outline),
                            ),
                            child: RawImage(
                              image: preview.image,
                              fit: BoxFit.contain,
                            ),
                          ),
                        ),
                      )
                    : _previewFailed
                        ? Icon(Icons.error_outline,
                            color: palette.textSecondary)
                        : const Center(
                            child: SizedBox.square(
                              dimension: 24,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          ),
              )
            else
              Icon(Icons.picture_as_pdf_outlined,
                  size: 40, color: palette.textSecondary),
            const SizedBox(width: Space.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    file.name ?? 'PDF',
                    overflow: TextOverflow.ellipsis,
                    style: text.titleMedium?.copyWith(color: palette.text),
                  ),
                  const SizedBox(height: Space.xs),
                  Text(
                    details,
                    style:
                        text.bodyMedium?.copyWith(color: palette.textSecondary),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _fields(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    if (_tool.needsPages && _previewFailed) {
      return [
        Text(previewFailedMessage,
            style: text.bodyMedium?.copyWith(color: palette.text)),
      ];
    }
    switch (_tool) {
      case PdfTool.compress:
        return [
          Text('Size', style: text.titleSmall),
          RadioGroup<PdfCompressLevel>(
            groupValue: _level,
            onChanged: (value) =>
                setState(() => _level = value ?? PdfCompressLevel.balanced),
            child: const Column(
              children: [
                RadioListTile<PdfCompressLevel>(
                  value: PdfCompressLevel.balanced,
                  title: Text('Balanced'),
                  subtitle: Text('Sharp on screen and in print'),
                  contentPadding: EdgeInsets.zero,
                ),
                RadioListTile<PdfCompressLevel>(
                  value: PdfCompressLevel.smallest,
                  title: Text('Smallest'),
                  subtitle: Text('For sending; photos lose some detail'),
                  contentPadding: EdgeInsets.zero,
                ),
              ],
            ),
          ),
        ];
      case PdfTool.rotate:
        return [
          Text('Turn', style: text.titleSmall),
          const SizedBox(height: Space.sm),
          SegmentedButton<int>(
            segments: const [
              ButtonSegment(
                  value: 1,
                  icon: Icon(Icons.rotate_right),
                  label: Text('Right')),
              ButtonSegment(value: 2, label: Text('180°')),
              ButtonSegment(
                  value: 3, icon: Icon(Icons.rotate_left), label: Text('Left')),
            ],
            selected: {_quarterTurns},
            onSelectionChanged: (value) =>
                setState(() => _quarterTurns = value.single),
          ),
          const SizedBox(height: Space.lg),
          Text('Pages', style: text.titleSmall),
          RadioGroup<bool>(
            groupValue: _allPages,
            onChanged: (value) => setState(() {
              _allPages = value ?? true;
              final count = _pageCount;
              if (!_allPages && count != null && _from.text.isEmpty) {
                _from.text = '1';
                _to.text = '$count';
              }
            }),
            child: const Column(
              children: [
                RadioListTile<bool>(
                  value: true,
                  title: Text('All pages'),
                  contentPadding: EdgeInsets.zero,
                ),
                RadioListTile<bool>(
                  value: false,
                  title: Text('Some pages'),
                  contentPadding: EdgeInsets.zero,
                ),
              ],
            ),
          ),
          if (!_allPages) _rangeFields(context),
        ];
      case PdfTool.extract:
        return [
          Text('Pages to keep', style: text.titleSmall),
          const SizedBox(height: Space.sm),
          _rangeFields(context),
        ];
      case PdfTool.protect:
        final mismatch =
            _confirm.text.isNotEmpty && _password.text != _confirm.text;
        return [
          _passwordField('Password', _password, autofocus: true),
          const SizedBox(height: Space.md),
          _passwordField(
            'Confirm password',
            _confirm,
            error: mismatch ? "The passwords don't match" : null,
          ),
        ];
      case PdfTool.unlock:
        return [
          _passwordField('Password', _password, autofocus: true),
        ];
      case PdfTool.repair:
        return const [];
    }
  }

  Widget _rangeFields(BuildContext context) {
    final count = _pageCount;
    final typed = _from.text.isNotEmpty && _to.text.isNotEmpty;
    final error = typed && _range == null && count != null
        ? 'Enter pages from 1 to $count, the first no later than the last'
        : null;
    InputDecoration decoration(String label) => InputDecoration(
          labelText: label,
          border: const OutlineInputBorder(),
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _from,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: decoration('From page'),
              ),
            ),
            const SizedBox(width: Space.md),
            Expanded(
              child: TextField(
                controller: _to,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: decoration('To page'),
              ),
            ),
          ],
        ),
        if (error != null) ...[
          const SizedBox(height: Space.sm),
          Text(
            error,
            style: Theme.of(context)
                .textTheme
                .bodySmall
                ?.copyWith(color: Theme.of(context).colorScheme.error),
          ),
        ],
      ],
    );
  }

  Widget _passwordField(
    String label,
    TextEditingController controller, {
    bool autofocus = false,
    String? error,
  }) =>
      TextField(
        controller: controller,
        autofocus: autofocus,
        obscureText: _hidden,
        autocorrect: false,
        enableSuggestions: false,
        enableIMEPersonalizedLearning: false,
        keyboardType: TextInputType.visiblePassword,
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

  Widget _result(BuildContext context, ResultPdf result) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final protected = _tool == PdfTool.protect;
    final before = _file?.size ?? 0;
    final summary = _tool == PdfTool.compress
        ? compressedSummary(before, result.bytes)
        : null;
    // A copy no smaller than the original isn't worth saving.
    if (_tool == PdfTool.compress && summary == null) {
      return ToolStatus(
        icon: Icons.info_outline,
        title: notSmallerTitle,
        body: notSmallerMessage,
        action: OutlinedButton(
          onPressed: _again,
          child: const Text('Back'),
        ),
      );
    }
    return ListView(
      padding: const EdgeInsets.all(Space.lg),
      children: [
        Icon(Icons.check_circle_outline, size: 48, color: palette.accent),
        const SizedBox(height: Space.md),
        Semantics(
          liveRegion: true,
          child: Text(
            _tool.done,
            textAlign: TextAlign.center,
            style: text.titleLarge?.copyWith(color: palette.text),
          ),
        ),
        const SizedBox(height: Space.xs),
        Text(
          '${summary ?? '${formatSize(result.bytes)}.'} Save it to keep it: it is '
          'deleted when you leave this screen.',
          textAlign: TextAlign.center,
          style: text.bodyMedium?.copyWith(color: palette.textSecondary),
        ),
        if (result.notices.isNotEmpty) ...[
          const SizedBox(height: Space.lg),
          DocumentNotices(result.notices),
        ],
        const SizedBox(height: Space.xl),
        FilledButton.icon(
          onPressed: _saving ? null : () => _save(result),
          icon: const Icon(Icons.save_alt),
          label: const Text('Save to device'),
        ),
        // A protected copy needs its password to open, which the viewer
        // doesn't ask for.
        if (!protected) ...[
          const SizedBox(height: Space.sm),
          OutlinedButton.icon(
            onPressed: () => _view(result),
            icon: const Icon(Icons.visibility_outlined),
            label: const Text('View'),
          ),
        ],
        const SizedBox(height: Space.sm),
        TextButton(
          style: TextButton.styleFrom(foregroundColor: palette.text),
          onPressed: _again,
          child: const Text('Back'),
        ),
      ],
    );
  }
}
