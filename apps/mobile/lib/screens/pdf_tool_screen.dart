import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_picker.dart';
import '../documents/pdf_tools_backend.dart';
import '../documents/viewer_backend.dart';
import '../library/library.dart';
import '../src/rust/api/probe.dart';
import '../src/rust/api/transform.dart';
import '../theme/tokens.dart';
import '../widgets/file_picking.dart';
import '../widgets/first_page.dart';
import '../widgets/jacket.dart';
import '../widgets/page_grid.dart';
import '../widgets/paper.dart';
import '../widgets/password_field.dart';
import '../widgets/screens.dart';
import '../widgets/small_pages.dart';
import '../widgets/tool_drawing.dart';
import '../widgets/tool_layouts.dart';
import 'viewer_screen.dart' show viewerBackendProvider;

/// The core the PDF tools use. Tests override it.
final pdfToolsBackendProvider = Provider<PdfToolsBackend>(
  (ref) => CorePdfToolsBackend(),
);

/// The single-file PDF tools. Each is one transform in the isolated service.
enum PdfTool {
  compress(
    drawing: ToolDrawing.compress,
    title: 'Compress',
    action: 'Compress',
    busy: 'Compressing…',
    done: 'Your PDF is smaller',
    suffix: 'compressed',
  ),
  rotate(
    drawing: ToolDrawing.rotate,
    title: 'Rotate',
    action: 'Rotate',
    busy: 'Turning the pages…',
    done: 'Your pages are turned',
    suffix: 'rotated',
  ),
  extract(
    drawing: ToolDrawing.extract,
    title: 'Extract pages',
    action: 'Extract',
    busy: 'Taking the pages out…',
    done: 'Your pages are ready',
    suffix: 'pages',
  ),
  protect(
    drawing: ToolDrawing.password,
    title: 'Password',
    action: 'Add password',
    busy: 'Adding the password…',
    done: 'Password added',
    suffix: 'protected',
  ),
  unlock(
    drawing: ToolDrawing.password,
    title: 'Password',
    action: 'Remove password',
    busy: 'Removing the password…',
    done: 'Password removed',
    suffix: 'unlocked',
  ),
  repair(
    drawing: ToolDrawing.repair,
    title: 'Repair',
    action: 'Repair',
    busy: 'Repairing…',
    done: 'Your PDF is rewritten',
    suffix: 'repaired',
  );

  const PdfTool({
    required this.drawing,
    required this.title,
    required this.action,
    required this.busy,
    required this.done,
    required this.suffix,
  });

  final ToolDrawing drawing;

  /// Over the screen. Adding and removing a password share one.
  final String title;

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
      PdfTool.repair => 'This PDF could not be repaired',
    };

/// Why the tool did not finish, in the user's words.
String toolFailureReason(PdfTool tool, BridgeErrorKind kind) =>
    switch ((tool, kind)) {
      (PdfTool.unlock, BridgeErrorKind.engineFailed) =>
        'The password may be wrong. Check it and try again. Your file was '
            'not changed.',
      (PdfTool.unlock, BridgeErrorKind.refused) =>
        "This file isn't a PDF PaperWarden can open, or it is too large.",
      (PdfTool.repair, BridgeErrorKind.refused) ||
      (PdfTool.repair, BridgeErrorKind.engineFailed) =>
        'Too much of it is missing. Your file was not changed. If someone '
            'sent it to you, ask them to send it again.',
      (_, BridgeErrorKind.refused) =>
        "This file isn't a PDF PaperWarden can open, is protected by a "
            'password, or is too large. If it has a password, remove it '
            'first with the Password tool.',
      (_, BridgeErrorKind.invalidInput) =>
        "Those pages aren't in this PDF. Check the page numbers.",
      (_, BridgeErrorKind.timedOut) => 'This took too long and was stopped.',
      (_, BridgeErrorKind.storage) =>
        "There isn't enough space on this phone for the result.",
      _ => 'Something went wrong. Your file was not changed.',
    };

/// What Compress saved of [before]: "74%", or null if the result is not
/// smaller.
String? compressedShare(int before, int after) {
  if (before <= 0 || after >= before) return null;
  final saved = ((before - after) * 100 / before).floor();
  return saved < 1 ? 'Less than 1%' : '$saved%';
}

/// Shown when Compress could not make the file smaller.
const notSmallerTitle = 'Already compact';
const notSmallerMessage =
    "PaperWarden couldn't make this PDF smaller: its images are already "
    'compressed, or it has none it can shrink. Keep your original.';

/// Shown when page 1 could not be drawn, so the page count is unknown.
const previewFailedMessage =
    "PaperWarden couldn't open this PDF. If it has a password, remove it "
    'first with the Password tool.';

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

class _PdfToolScreenState extends ConsumerState<PdfToolScreen> with PicksFile {
  _Phase _phase = const _Choosing();
  PickedPdf? _file;

  /// The pages, for the tools that need to know how many there are.
  SmallPages? _pages;
  ViewerCancel? _opening;
  var _previewFailed = false;

  // Options.
  late var _tool = widget.tool;
  var _quarterTurns = 1;
  var _allPages = true;
  final _from = TextEditingController();
  final _to = TextEditingController();
  final _password = TextEditingController();
  final _again = TextEditingController();
  var _level = PdfCompressLevel.balanced;

  /// Why the password could not be removed, until it is typed again.
  String? _mistake;

  /// Read once: `dispose` still needs it, and `ref` is gone by then.
  late final PdfToolsBackend _backend;

  List<TextEditingController> get _fields => [_from, _to, _password, _again];

  @override
  void initState() {
    super.initState();
    _backend = ref.read(pdfToolsBackendProvider);
    for (final field in _fields) {
      field.addListener(_changed);
    }
    _password.addListener(() => _mistake = null);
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
    _closePages();
    _file?.release();
    for (final field in _fields) {
      field.dispose();
    }
    super.dispose();
  }

  void _closePages() {
    _opening?.cancel();
    _opening = null;
    _pages?.dispose();
    _pages = null;
    _previewFailed = false;
  }

  Future<void> _pick() async {
    final password = _tool == PdfTool.protect || _tool == PdfTool.unlock;
    final file = await pickFile(lockedToo: password);
    if (file == null) return;
    final locked = password ? await asksForPassword(file) : null;
    if (!mounted) return file.release();
    setState(() {
      // A PDF that has a password is here to lose it, any other to get one.
      if (locked != null) _tool = locked ? PdfTool.unlock : PdfTool.protect;
      _closePages();
      _file?.release();
      _file = file;
      for (final field in _fields) {
        field.clear();
      }
      _phase = const _Choosing();
      _allPages = true;
      _level = PdfCompressLevel.balanced;
    });
    if (_tool.needsPages) await _openPages(file);
  }

  Future<void> _openPages(PickedPdf file) async {
    final cancel = _opening = ViewerCancel();
    final ratio = MediaQuery.devicePixelRatioOf(context);
    try {
      final pages = await SmallPages.open(
        ref.read(viewerBackendProvider),
        file.path,
        width: (160 * ratio).round(),
        cancel: cancel,
      );
      if (!mounted || cancel.isCancelled) return pages.dispose();
      setState(() {
        _pages = pages;
        _from.text = '1';
        _to.text = '${pages.pageCount}';
      });
    } on BridgeError {
      if (!mounted || cancel.isCancelled) return;
      setState(() => _previewFailed = true);
    }
  }

  int? get _pageCount => _pages?.pageCount;

  /// The page range typed in, or null if it isn't a valid one.
  (int, int)? get _range {
    final count = _pageCount;
    final from = int.tryParse(_from.text.trim());
    final to = int.tryParse(_to.text.trim());
    if (count == null || from == null || to == null) return null;
    if (from < 1 || to < from || to > count) return null;
    return (from, to);
  }

  /// A first tap chooses one page, a second everything between the two.
  void _tapPage(int page) {
    final range = _range;
    final one = range != null && range.$1 == range.$2 ? range.$1 : page;
    _from.text = '${page < one ? page : one}';
    _to.text = '${page < one ? one : page}';
  }

  bool get _ready => switch (_tool) {
        PdfTool.rotate => _pageCount != null && (_allPages || _range != null),
        PdfTool.extract => _range != null,
        PdfTool.protect => NewPassword.ready(_password, _again),
        PdfTool.unlock => _password.text.isNotEmpty,
        PdfTool.compress || PdfTool.repair => true,
      };

  PdfTransform _transform() {
    final some = _tool == PdfTool.extract || !_allPages;
    final range = some ? _range : null;
    return pdfTransform(
      switch (_tool) {
        PdfTool.compress => PdfTransformKind.compress,
        PdfTool.rotate => PdfTransformKind.rotate,
        PdfTool.extract => PdfTransformKind.extract,
        PdfTool.protect => PdfTransformKind.encrypt,
        PdfTool.unlock => PdfTransformKind.decrypt,
        PdfTool.repair => PdfTransformKind.rewrite,
      },
      quarterTurns: _tool == PdfTool.rotate ? _quarterTurns : 0,
      firstPage: range?.$1 ?? 1,
      lastPage: range?.$2,
      password: _password.text,
      // The same password opens and owns the file: whoever can open it may
      // also print and change it.
      ownerPassword: _tool == PdfTool.protect ? _password.text : '',
      compressLevel: _level,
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
    String? mistake;
    try {
      next = _Done(await _backend.transform(file.path, transform, cancel));
    } on BridgeError catch (error) {
      if (_tool == PdfTool.unlock &&
          error.kind == BridgeErrorKind.engineFailed) {
        mistake = toolFailureReason(_tool, error.kind);
      }
      next = error.kind == BridgeErrorKind.cancelled || mistake != null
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
        _again.clear();
      }
      _mistake = mistake;
    });
  }

  void _back() {
    final phase = _phase;
    if (phase is _Done) _backend.discard(phase.result);
    setState(() => _phase = const _Choosing());
  }

  @override
  Widget build(BuildContext context) {
    final file = _file;
    return switch (_phase) {
      _Choosing() => file == null
          ? ToolStart(
              title: _tool.title,
              message: _intro,
              drawing: _tool.drawing,
              action: JacketAction('Choose PDF', picking ? null : _pick),
            )
          : _tool == PdfTool.rotate
              ? _rotating(file)
              : _choosing(context, file),
      _Working(:final cancel) => ToolWorking(
          tool: _tool.title,
          status: _tool.busy,
          path: _tool == PdfTool.unlock ? null : file?.path,
          onCancel: cancel.cancel,
        ),
      _Done(:final result) => _result(result),
      _Failed(:final kind) => ToolStart(
          title: toolFailedTitle(_tool),
          message: toolFailureReason(_tool, kind),
          drawing: _tool.drawing,
          failed: true,
          action: _tool == PdfTool.repair
              ? JacketAction('Choose another', picking ? null : _pick)
              : JacketAction('Back', _back),
        ),
    };
  }

  String get _intro => switch (_tool) {
        PdfTool.compress =>
          'Photos and scans in a PDF are made smaller. Text and drawings '
              'stay exactly as they are.',
        PdfTool.rotate => 'Turn all pages of a PDF, or some of them.',
        PdfTool.extract => 'Keep some pages of a PDF as a new one.',
        PdfTool.protect ||
        PdfTool.unlock =>
          'Make a copy that only opens with a password, or a copy of a '
              'locked PDF that opens without one.',
        PdfTool.repair =>
          'For a PDF that is damaged or will not open. PaperWarden reads it '
              'and writes it again, fixing what it can.',
      };

  Widget _choosing(BuildContext context, PickedPdf file) {
    final grid = _tool == PdfTool.extract ? _pages : null;
    final range = _range;
    final count = range == null ? 0 : range.$2 - range.$1 + 1;
    return SheetScreen(
      title: _tool.title,
      jacket: JacketBar(
        JacketAction(
          _tool == PdfTool.extract && count > 0
              ? 'Extract ${count == 1 ? '1 page' : '$count pages'}'
              : _tool.action,
          _ready ? _run : null,
        ),
      ),
      slivers: [
        if (grid != null)
          SliverPadding(
            padding: const EdgeInsets.only(top: Space.xl),
            sliver: SliverGrid.builder(
              gridDelegate: pageGridDelegate(context),
              itemCount: grid.pageCount,
              itemBuilder: (context, index) {
                final page = index + 1;
                return PageChoice(
                  label: '$page',
                  semanticLabel: 'Page $page',
                  chosen: range != null && page >= range.$1 && page <= range.$2,
                  onTap: () => _tapPage(page),
                  child: SmallPage(grid, page),
                );
              },
            ),
          ),
      ],
      children: [
        FileRow(
          path: file.path,
          name: paperName(file.name ?? 'PDF'),
          size: formatSize(file.size),
          pages: _pageCount,
          onChange: picking ? null : _pick,
        ),
        ..._options,
      ],
    );
  }

  List<Widget> get _options => switch (_tool) {
        PdfTool.compress => [
            const SectionLabel('How small'),
            ChoiceRow(
              title: 'Balanced',
              note: 'Sharp on screen and in print',
              chosen: _level == PdfCompressLevel.balanced,
              onTap: () => setState(() => _level = PdfCompressLevel.balanced),
            ),
            ChoiceRow(
              title: 'Smallest',
              note: 'For sending. Photos lose detail',
              chosen: _level == PdfCompressLevel.smallest,
              onTap: () => setState(() => _level = PdfCompressLevel.smallest),
            ),
            const Hint(
              'Photos and scans are made smaller. Text stays the same.',
            ),
          ],
        PdfTool.extract => [
            if (_previewFailed)
              const Mistake(previewFailedMessage)
            else
              ..._rangeFields,
          ],
        PdfTool.protect || PdfTool.unlock => [
            Padding(
              padding: const EdgeInsets.symmetric(vertical: Space.xl),
              child: CellBar(
                values: const [PdfTool.protect, PdfTool.unlock],
                label: (tool) => tool == PdfTool.protect ? 'Add' : 'Remove',
                chosen: _tool,
                onChosen: (tool) => setState(() {
                  _tool = tool;
                  _password.clear();
                  _again.clear();
                }),
              ),
            ),
            if (_tool == PdfTool.protect)
              NewPassword(
                password: _password,
                again: _again,
                onSubmitted: _run,
              )
            else ...[
              PasswordField(
                controller: _password,
                label: 'Password',
                wrong: _mistake != null,
                onSubmitted: (_) => _run(),
              ),
              if (_mistake != null) Mistake(_mistake!),
              const Hint(
                'You get a copy that opens without a password. The original '
                'does not change.',
              ),
            ],
          ],
        PdfTool.rotate => const [],
        PdfTool.repair => const [
            Hint(
              'You get a new copy. The original does not change.',
              top: Space.xl,
            ),
          ],
      };

  List<Widget> get _rangeFields {
    final count = _pageCount;
    final typed = _from.text.isNotEmpty && _to.text.isNotEmpty;
    Widget field(String label, TextEditingController controller) => Expanded(
          child: TextField(
            controller: controller,
            enabled: count != null,
            keyboardType: TextInputType.number,
            inputFormatters: [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(6),
            ],
            decoration: InputDecoration(labelText: label),
          ),
        );
    return [
      const SizedBox(height: Space.lg),
      Row(children: [field('From page', _from), field('To page', _to)]),
      if (typed && _range == null && count != null)
        Mistake(
          'Enter pages from 1 to $count, the first no later than the last.',
        ),
    ];
  }

  Widget _rotating(PickedPdf file) {
    final count = _pageCount;
    return StageScreen(
      title: _tool.title,
      height: 264,
      actions: [
        LinkButton('Change', onPressed: picking ? null : _pick),
      ],
      page: ExcludeSemantics(
        child: SizedBox(
          height: 264,
          child: Center(
            child: FirstPage(
              file.path,
              width: 160,
              builder: (context, page) => AnimatedRotation(
                // Left is a turn back, not three turns on.
                turns: (_quarterTurns == 3 ? -1 : _quarterTurns) / 4,
                duration: Motion.of(context, Motion.arrive),
                curve: Curves.easeOutCubic,
                child: DressedPage(
                  width: aspectOf(page) > 1 ? 228 : 160,
                  aspectRatio: aspectOf(page),
                  child: page == null ? null : PagePicture(page),
                ),
              ),
            ),
          ),
        ),
      ),
      jacket: JacketBar(JacketAction(_tool.action, _ready ? _run : null)),
      children: [
        if (_previewFailed)
          const Mistake(previewFailedMessage)
        else ...[
          const SectionLabel('Turn', first: true, rule: false),
          CellBar(
            values: const [3, 2, 1],
            label: (turns) => const ['Right', '180°', 'Left'][turns - 1],
            chosen: _quarterTurns,
            onChosen: (turns) => setState(() => _quarterTurns = turns),
          ),
          if (count != null && count > 1) ...[
            const SectionLabel('Pages', rule: false),
            CellBar(
              values: const [true, false],
              label: (all) => !all
                  ? 'Some pages'
                  : count == 2
                      ? 'Both pages'
                      : 'All pages',
              chosen: _allPages,
              onChosen: (all) => setState(() => _allPages = all),
            ),
          ],
          if (!_allPages) ..._rangeFields,
        ],
      ],
    );
  }

  Widget _result(ResultPdf result) {
    final before = _file?.size ?? 0;
    final share = _tool == PdfTool.compress
        ? compressedShare(before, result.bytes)
        : null;
    // A copy no smaller than the original isn't worth saving.
    if (_tool == PdfTool.compress && share == null) {
      return ToolStart(
        title: notSmallerTitle,
        message: notSmallerMessage,
        drawing: _tool.drawing,
        failed: true,
        action: JacketAction('Back', _back),
      );
    }
    return ToolDone(
      tool: _tool.title,
      title: _tool.done,
      result: result,
      name: resultFileName(_file?.name, _tool),
      locked: _tool == PdfTool.protect,
      save: _backend.save,
      noteAs: switch (_tool) {
        PdfTool.protect || PdfTool.unlock => _tool.action,
        _ => _tool.title,
      },
      facts: [
        if (share != null) ...[
          ('Was', formatSize(before)),
          ('Now', formatSize(result.bytes)),
          ('Saved', share),
        ],
      ],
      onBack: _back,
    );
  }
}
