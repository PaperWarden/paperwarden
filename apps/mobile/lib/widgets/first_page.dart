import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/viewer_backend.dart';
import '../screens/viewer_screen.dart' show viewerBackendProvider;
import '../theme/tokens.dart';
import 'jacket.dart';
import 'paper.dart';

/// Draws page 1 of the private copy at [path] and hands it to [builder]: null
/// until it is drawn, and for good if it can't be. A picture is a help, never
/// needed, so failing at it is not shown.
class FirstPage extends ConsumerStatefulWidget {
  const FirstPage(
    this.path, {
    super.key,
    required this.width,
    required this.builder,
    this.onPages,
  });

  /// Null stays a blank page.
  final String? path;

  /// How wide it is shown.
  final double width;
  final Widget Function(BuildContext context, PageImage? page) builder;

  /// Called with how many pages there are, once that is known.
  final ValueChanged<int>? onPages;

  @override
  ConsumerState<FirstPage> createState() => _FirstPageState();
}

class _FirstPageState extends ConsumerState<FirstPage> {
  PageImage? _page;
  ViewerCancel? _cancel;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_cancel == null) _load();
  }

  @override
  void didUpdateWidget(FirstPage old) {
    super.didUpdateWidget(old);
    if (old.path == widget.path) return;
    _clear();
    _load();
  }

  @override
  void dispose() {
    _clear();
    super.dispose();
  }

  void _clear() {
    _cancel?.cancel();
    _page?.dispose();
    _page = null;
  }

  Future<void> _load() async {
    final path = widget.path;
    if (path == null) return;
    final cancel = _cancel = ViewerCancel();
    final ratio = MediaQuery.devicePixelRatioOf(context);
    final width = (widget.width * ratio).round();
    try {
      final page = await ref.read(viewerBackendProvider).render(
            path,
            page: 0,
            maxWidth: width,
            maxHeight: width * 2,
            cancel: cancel,
          );
      if (!mounted || cancel.isCancelled) {
        page.dispose();
        return;
      }
      setState(() => _page = page);
      widget.onPages?.call(page.pageCount);
    } on Object {
      // It stays a blank page.
    }
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _page);
}

/// The pixels of a page, filling what holds them.
class PagePicture extends StatelessWidget {
  const PagePicture(this.page, {super.key});

  final PageImage page;

  @override
  Widget build(BuildContext context) => RawImage(
        image: page.image,
        fit: BoxFit.fill,
        width: double.infinity,
        height: double.infinity,
        filterQuality: FilterQuality.medium,
      );
}

/// Width over height of [page], or of A4 before there is one.
double aspectOf(PageImage? page) => page == null
    ? DressedPage.pageAspect
    : page.image.width / page.image.height;

/// The file a tool works on: its first page, its name, and "Change".
class FileRow extends StatelessWidget {
  const FileRow({
    super.key,
    required this.path,
    required this.name,
    required this.size,
    this.pages,
    this.onChange,
    this.onPages,
    this.trailing = const [],
  });

  final String path;
  final String name;

  /// "1.2 MB".
  final String size;

  /// How many pages it has, if that is known; else the picture tells.
  final int? pages;
  final VoidCallback? onChange;
  final ValueChanged<int>? onPages;
  final List<Widget> trailing;

  @override
  Widget build(BuildContext context) => FirstPage(
        path,
        width: PageSlot.width,
        onPages: onPages,
        builder: (context, page) {
          final count = pages ?? page?.pageCount;
          return PaperRow(
            page: true,
            // Beside buttons, very large text needs the picture's room.
            leading: trailing.isNotEmpty &&
                    MediaQuery.textScalerOf(context).scale(16) >= 16 * 1.6
                ? null
                : PageSlot(
                    aspectRatio: aspectOf(page),
                    child: page == null ? null : PagePicture(page),
                  ),
            title: name,
            maxLines: 2,
            note: [
              if (count != null) count == 1 ? '1 page' : '$count pages',
              size,
            ].join(' · '),
            link: onChange == null ? null : 'Change',
            onTap: onChange,
            trailing: trailing,
          );
        },
      );
}

/// Page 1 of [path] on a desk, in the jacket if [jacket].
class StandingPage extends StatelessWidget {
  const StandingPage(
    this.path, {
    super.key,
    required this.width,
    this.jacket = false,
  });

  /// Null for a page that can't be drawn, such as one with a password.
  final String? path;
  final double width;

  /// The jacket closes over the page as it comes up.
  final bool jacket;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
        child: FirstPage(
          path,
          width: width,
          builder: (context, page) => TweenAnimationBuilder<double>(
            tween: Tween(begin: jacket ? 0 : 1, end: 1),
            duration: Motion.of(context, Motion.close),
            curve: Curves.easeInOutCubic,
            builder: (context, closed, _) => DressedPage(
              width: width,
              aspectRatio: aspectOf(page),
              jacket: jacket,
              closed: closed,
              child: page == null ? null : PagePicture(page),
            ),
          ),
        ),
      );
}
