import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/result_files.dart';
import '../library/library.dart';
import '../platform_support.dart';
import '../screens/guard_screen.dart' show openGuard;
import '../screens/viewer_screen.dart' show ViewerScreen;
import '../settings/tool_pages.dart';
import '../theme/palette.dart';
import '../theme/tokens.dart';
import 'document_notices.dart';
import 'first_page.dart';
import 'jacket.dart';
import 'paper.dart';
import 'screens.dart';
import 'tool_drawing.dart';

/// Shown after saving.
const savedMessage = 'Saved';

/// Shown when the file could not be written.
const saveFailedMessage = "Couldn't save the file";

/// The other way to begin where the camera or a PDF comes first.
const useImageLabel = 'Use an image instead';

/// A file size for people: "512 KB", "3.4 MB".
String formatSize(int bytes) {
  const kb = 1024;
  const mb = kb * 1024;
  if (bytes < kb) return '$bytes bytes';
  if (bytes < mb) return '${(bytes / kb).round()} KB';
  return '${(bytes / mb).toStringAsFixed(1)} MB';
}

/// A tool with nothing to work on: what it does, or why it could not, and its
/// drawing standing in the jacket.
///
/// Where the user turned these pages off, a tool that is just being opened
/// does its [action] at once. The page is what is left if they choose nothing.
class ToolStart extends ConsumerStatefulWidget {
  const ToolStart({
    super.key,
    required this.title,
    required this.message,
    required this.drawing,
    required this.action,
    this.second,
    this.failed = false,
    this.more = const [],
  });

  final String title;
  final String message;
  final ToolDrawing drawing;
  final JacketAction action;

  /// Another way to begin, as a link under everything else.
  final JacketAction? second;

  /// Whether it tells of a failure, which is read out at once.
  final bool failed;

  /// Under [message].
  final List<Widget> more;

  @override
  ConsumerState<ToolStart> createState() => _ToolStartState();
}

class _ToolStartState extends ConsumerState<ToolStart> {
  @override
  void initState() {
    super.initState();
    if (widget.failed || ref.read(toolPagesProvider)) return;
    // The first frame is drawn before the route starts to move.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // Not when the tool comes back to this page later on.
      final opening =
          ModalRoute.of(context)?.animation?.status == AnimationStatus.forward;
      if (opening) widget.action.onPressed?.call();
    });
  }

  @override
  Widget build(BuildContext context) => SheetScreen(
        title: widget.title,
        jacket: JacketBar(
          widget.action,
          ground: Colors.transparent,
        ),
        fill: Padding(
          padding: const EdgeInsets.only(top: Space.xxxl),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 160),
            child: CustomSingleChildLayout(
              delegate: _InTheJacket(MediaQuery.viewPaddingOf(context).bottom),
              child: FittedBox(
                fit: BoxFit.fitWidth,
                child: widget.drawing.picture(width: 340),
              ),
            ),
          ),
        ),
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: Semantics(
                liveRegion: widget.failed,
                child: Text(widget.message),
              ),
            ),
          ),
          ...widget.more,
          if (widget.second case final second?)
            Padding(
              padding: const EdgeInsets.only(top: Space.xs),
              child: LinkButton(
                second.label,
                onPressed: second.onPressed,
                alignment: Alignment.centerLeft,
              ),
            ),
        ],
      );
}

/// Stands a drawing with its foot behind the jacket, or right under the text
/// where there is no room for that.
class _InTheJacket extends SingleChildLayoutDelegate {
  const _InTheJacket(this.inset);

  /// Of the phone's own bar, under the jacket.
  final double inset;

  /// How much of the jacket's height is above the drawing's foot.
  static const _foot = 26.0;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints.tightFor(
        width: math.min(constraints.maxWidth - 20, 400),
      );

  @override
  Offset getPositionForChild(Size size, Size childSize) => Offset(
        (size.width - childSize.width) / 2,
        math.max(0, size.height - inset - _foot - childSize.height),
      );

  @override
  bool shouldRelayout(_InTheJacket old) => old.inset != inset;
}

/// A tool at work: the jacket over the page, what is being done, and Cancel.
class ToolWorking extends StatefulWidget {
  const ToolWorking({
    super.key,
    required this.tool,
    required this.status,
    required this.onCancel,
    this.path,
    this.done,
    this.count,
    this.note,
  });

  final String tool;
  final String status;
  final VoidCallback? onCancel;

  /// The file being worked on; a blank page stands for it without one.
  final String? path;

  /// How many of [count] pages or files are done, where that is known.
  final int? done;
  final int? count;
  final String? note;

  @override
  State<ToolWorking> createState() => _ToolWorkingState();
}

class _ToolWorkingState extends State<ToolWorking>
    with SingleTickerProviderStateMixin {
  /// The jacket closes and opens while there is no count to show.
  late final AnimationController _move = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _move.stop();
    } else if (!_move.isAnimating) {
      _move.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _move.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final palette = context.palette;
    final path = widget.path;
    final count = widget.count;
    Widget page(Widget? picture, double aspect) => AnimatedBuilder(
          animation: _move,
          builder: (context, picture) => DressedPage(
            width: 216,
            aspectRatio: aspect,
            jacket: true,
            closed: Curves.easeInOut.transform(_move.value) * 0.7,
            child: picture,
          ),
          child: picture,
        );
    return DeskScreen(
      title: widget.tool,
      leading: Leading.none,
      child: Column(
        children: [
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(
                  Space.xl, Space.xxxl, Space.xl, Space.xl),
              children: [
                ExcludeSemantics(
                  child: Center(
                    child: path == null
                        ? page(null, DressedPage.pageAspect)
                        : FirstPage(
                            path,
                            width: 216,
                            builder: (context, drawn) => page(
                              drawn == null ? null : PagePicture(drawn),
                              aspectOf(drawn),
                            ),
                          ),
                  ),
                ),
                const SizedBox(height: 40),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    widget.status,
                    style: text.headlineLarge?.copyWith(color: palette.onField),
                  ),
                ),
                if (widget.note != null) ...[
                  const SizedBox(height: Space.sm),
                  Text(widget.note!),
                ],
                if (count != null && count > 1 && count <= PageTally.most) ...[
                  const SizedBox(height: Space.xl),
                  PageTally(widget.done ?? 0, count),
                ],
              ],
            ),
          ),
          if (widget.onCancel != null) PlainBar('Cancel', widget.onCancel),
        ],
      ),
    );
  }
}

/// One outlined button at the bottom, for stopping what is going on.
class PlainBar extends StatelessWidget {
  const PlainBar(this.label, this.onPressed, {super.key});

  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.fromLTRB(
          Space.xl,
          Space.md,
          Space.xl,
          Space.lg + MediaQuery.viewPaddingOf(context).bottom,
        ),
        child: SizedBox(
          width: double.infinity,
          child: OutlinedButton(onPressed: onPressed, child: Text(label)),
        ),
      );
}

/// Asks before leaving with something that is deleted unless it is [saved].
class AsksToLeave extends StatefulWidget {
  const AsksToLeave({
    super.key,
    required this.saved,
    required this.message,
    required this.save,
    required this.child,
  });

  final bool saved;

  /// What is lost.
  final String message;

  /// Saves it. False if it was not, and then the screen stays.
  final Future<bool> Function() save;
  final Widget child;

  @override
  State<AsksToLeave> createState() => _AsksToLeaveState();
}

class _AsksToLeaveState extends State<AsksToLeave> {
  var _leaving = false;

  Future<void> _ask() async {
    final save = await askOnPaper(
      context,
      title: 'Leave without saving?',
      message: widget.message,
      yes: 'Save first',
      no: 'Leave',
    );
    if (save == null || !mounted) return;
    if (save && !await widget.save()) return;
    if (!mounted) return;
    setState(() => _leaving = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).pop();
    });
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: widget.saved || _leaving,
        onPopInvokedWithResult: (popped, _) {
          if (!popped) _ask();
        },
        child: widget.child,
      );
}

/// Asks before what the user did on [child] is lost by leaving it: boxes drawn,
/// pages moved, answers typed.
class AsksBeforeLosing extends StatelessWidget {
  const AsksBeforeLosing({
    super.key,
    required this.edited,
    required this.message,
    required this.child,
    this.changes,
  });

  /// Whether there is anything to lose. Not once there is a result: leaving
  /// that is asked about where it is shown.
  final bool Function() edited;

  /// What is lost.
  final String message;
  final Widget child;

  /// Tells when [edited] may have changed, if [child]'s owner isn't rebuilt
  /// then.
  final Listenable? changes;

  Future<void> _ask(BuildContext context) async {
    final stay = await askOnPaper(
      context,
      title: 'Leave without saving?',
      message: message,
      yes: 'Stay',
      no: 'Leave',
    );
    if (stay == false && context.mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: changes ?? const AlwaysStoppedAnimation<void>(null),
        builder: (context, child) => PopScope(
          canPop: !edited(),
          onPopInvokedWithResult: (popped, _) {
            if (!popped && edited()) _ask(context);
          },
          child: child!,
        ),
        child: child,
      );
}

/// What a tool made, until it is saved: the page, what was done, View and
/// Save. Every tool that makes one PDF ends here.
///
/// The result is deleted when the tool's screen closes, so leaving before it
/// is saved asks first.
class ToolDone extends ConsumerStatefulWidget {
  const ToolDone({
    super.key,
    required this.tool,
    required this.title,
    required this.result,
    required this.name,
    required this.save,
    required this.noteAs,
    this.detail,
    this.facts = const [],
    this.source = LibrarySource.made,
    this.guarded = false,
    this.locked = false,
    this.done,
    this.onBack,
    this.backLabel = 'Back',
    this.original = true,
    this.more = const [],
  });

  /// The desk's title.
  final String tool;

  /// "Your PDF is signed".
  final String title;
  final ResultPdf result;

  /// The name offered when saving.
  final String name;

  /// Asks the user where to save it. True if saved, false if the user
  /// cancelled; throws `PlatformException` if saving failed.
  final Future<bool> Function(ResultPdf result, String name) save;

  /// The name of the tool in the job history.
  final String noteAs;

  /// Before the size, such as "9 pages".
  final String? detail;

  /// What was done, in place of [detail] and the size.
  final List<(String, String)> facts;
  final LibrarySource source;

  /// Whether the copy is on guard: it wears the jacket.
  final bool guarded;

  /// Whether it has a password, so its pages can't be drawn.
  final bool locked;
  final Protection? done;

  /// Goes back to change something; the result is deleted.
  final VoidCallback? onBack;
  final String backLabel;

  /// Whether there is an original that stayed as it was.
  final bool original;

  /// What must be known before it is shared, until it is saved.
  final List<Widget> more;

  @override
  ConsumerState<ToolDone> createState() => _ToolDoneState();
}

class _ToolDoneState extends ConsumerState<ToolDone> {
  var _saving = false;
  var _saved = false;

  Future<bool> _save() async {
    if (_saving) return false;
    setState(() => _saving = true);
    String? message;
    var saved = false;
    try {
      saved = await widget.save(widget.result, widget.name);
      if (saved && mounted) {
        message = savedMessage;
        noteSaved(ref, widget.noteAs, widget.name,
            source: widget.source, done: widget.done);
      }
    } on PlatformException {
      message = saveFailedMessage;
    }
    if (!mounted) return saved;
    setState(() {
      _saving = false;
      _saved = _saved || saved;
    });
    if (message != null && !saved) say(context, message);
    return saved;
  }

  void _view() => Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => ViewerScreen(
            path: widget.result.path,
            name: widget.name,
            // It is looked at, not opened from somewhere.
            guard: false,
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final size = formatSize(widget.result.bytes);
    final facts = _saved
        ? [
            ('Name', widget.name),
            ('Size', size),
            if (widget.original) ('Your original', 'Not changed'),
          ]
        : widget.facts;
    final canGuard = _saved && !widget.guarded && hasEngineService;
    return AsksToLeave(
      saved: _saved,
      message: widget.original
          ? 'The new copy will be deleted. Your original stays as it is.'
          : 'The new PDF will be deleted.',
      save: _save,
      child: StageScreen(
        title: widget.tool,
        leading: Leading.close,
        height: 264,
        corner: true,
        actions: [LinkButton('View', onPressed: _view)],
        page: StandingPage(
          widget.locked ? null : widget.result.path,
          width: 184,
          jacket: widget.guarded,
        ),
        jacket: JacketBar(
          _saved
              ? canGuard
                  ? JacketAction(
                      'Put on guard',
                      () => openGuard(
                        context,
                        path: widget.result.path,
                        name: widget.name,
                      ),
                    )
                  : JacketAction('Done', () => Navigator.of(context).pop())
              : JacketAction('Save to device', _saving ? null : _save),
        ),
        children: [
          Padding(
            padding: const EdgeInsets.only(right: 40, bottom: Space.sm),
            child: Semantics(
              header: true,
              liveRegion: true,
              child: Text(
                _saved ? savedMessage : widget.title,
                style: text.headlineLarge,
              ),
            ),
          ),
          if (facts.isNotEmpty) ...[
            const ThickRule(),
            for (final (name, value) in facts) FactRow(name, value),
          ],
          if (!_saved)
            facts.isEmpty
                ? Text(
                    '${[
                      if (widget.detail != null) widget.detail!,
                      size
                    ].join(', ')}. '
                    'Save it now. It is deleted when you leave this screen.',
                  )
                : Hint('$size. Save it now. It is deleted when you leave '
                    'this screen.'),
          if (!_saved) ...widget.more,
          if (widget.result.notices.isNotEmpty && !_saved)
            DocumentNotices(widget.result.notices),
          if (widget.onBack != null && !_saved)
            LinkButton(
              widget.backLabel,
              onPressed: _saving ? null : widget.onBack,
              alignment: Alignment.centerLeft,
            ),
        ],
      ),
    );
  }
}

/// Files that are not one PDF, until they are saved.
class FilesDone extends StatefulWidget {
  const FilesDone({
    super.key,
    required this.tool,
    required this.title,
    required this.facts,
    required this.saveLabel,
    required this.save,
    required this.onBack,
    this.path,
    this.drawing,
  });

  final String tool;
  final String title;
  final List<(String, String)> facts;
  final String saveLabel;

  /// Asks where to save them and says how it went. True if they were saved.
  final Future<bool> Function() save;
  final VoidCallback onBack;

  /// The PDF they were made from, whose first page is shown.
  final String? path;

  /// In place of [path].
  final ToolDrawing? drawing;

  @override
  State<FilesDone> createState() => _FilesDoneState();
}

class _FilesDoneState extends State<FilesDone> {
  var _saving = false;
  var _saved = false;

  Future<bool> _save() async {
    if (_saving) return false;
    setState(() => _saving = true);
    final saved = await widget.save();
    if (mounted) {
      setState(() {
        _saving = false;
        _saved = _saved || saved;
      });
    }
    return saved;
  }

  @override
  Widget build(BuildContext context) {
    final path = widget.path;
    return AsksToLeave(
      saved: _saved,
      message: 'What was made will be deleted. Your original stays as it is.',
      save: _save,
      child: StageScreen(
        title: widget.tool,
        leading: Leading.close,
        height: 264,
        corner: true,
        page: path != null
            ? StandingPage(path, width: 184)
            : Center(child: widget.drawing?.picture(width: 184)),
        jacket: JacketBar(
          _saved
              ? JacketAction('Done', () => Navigator.of(context).pop())
              : JacketAction(widget.saveLabel, _saving ? null : _save),
        ),
        children: [
          Padding(
            padding: const EdgeInsets.only(right: 40, bottom: Space.sm),
            child: Semantics(
              header: true,
              liveRegion: true,
              child: Text(
                _saved ? savedMessage : widget.title,
                style: Theme.of(context).textTheme.headlineLarge,
              ),
            ),
          ),
          const ThickRule(),
          for (final (name, value) in widget.facts) FactRow(name, value),
          if (!_saved) ...[
            const Hint('Save it now. It is deleted when you leave this '
                'screen.'),
            LinkButton(
              'Back',
              onPressed: _saving ? null : widget.onBack,
              alignment: Alignment.centerLeft,
            ),
          ],
        ],
      ),
    );
  }
}
