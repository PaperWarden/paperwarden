import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../documents/document_copy.dart';
import '../documents/viewer_backend.dart';
import '../screens/viewer_screen.dart' show PageStore;
import '../theme/palette.dart';
import '../theme/tokens.dart';

/// Page [page] (from 0) of [store]: what [builder] makes of it once it is
/// drawn, and until then that it is being drawn, or could not be.
class StorePage extends StatefulWidget {
  const StorePage({
    super.key,
    required this.store,
    required this.page,
    required this.builder,
  });

  final PageStore store;
  final int page;
  final Widget Function(BuildContext context, ui.Image image, String text)
      builder;

  @override
  State<StorePage> createState() => _StorePageState();
}

class _StorePageState extends State<StorePage> {
  PageImage? _source;

  /// A handle of its own: the store may let go of the page first.
  ui.Image? _image;

  @override
  void initState() {
    super.initState();
    widget.store.addListener(_changed);
    _sync();
  }

  void _sync() {
    final source = widget.store.image(widget.page);
    if (identical(source, _source)) return;
    _image?.dispose();
    _source = source;
    _image = source?.image.clone();
  }

  void _changed() {
    if (mounted) setState(_sync);
  }

  @override
  void dispose() {
    widget.store.removeListener(_changed);
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final store = widget.store;
    final page = widget.page;
    final image = _image;
    final source = _source;
    if (image != null && source != null) {
      return widget.builder(context, image, source.text);
    }
    final label = pageLabel(page + 1, store.pageCount);
    final failed = store.isFailed(page);
    if (failed || store.isStopped(page)) {
      return InPage(
        title: failed ? pageFailed : pageCancelled,
        body: label,
        action: PageButton(
          failed ? 'Try again' : 'Show page',
          () => store.retry(page),
        ),
      );
    }
    return InPage(
      busy: true,
      title: 'Drawing ${label.toLowerCase()}…',
      action: store.isRendering(page)
          ? PageButton('Cancel', () => store.stop(page))
          : null,
    );
  }
}

/// A button on a page, which is white day and night.
class PageButton extends StatelessWidget {
  const PageButton(this.label, this.onPressed, {super.key});

  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => OutlinedButton(
        style: OutlinedButton.styleFrom(
          foregroundColor: Cloth.ink,
          side: const BorderSide(color: Cloth.ink, width: 1.5),
        ),
        onPressed: onPressed,
        child: Text(label),
      );
}

/// A page that is not drawn yet, or can't be: near its top, so it is in view
/// as soon as the page starts to be.
class InPage extends StatelessWidget {
  const InPage({
    super.key,
    required this.title,
    this.body,
    this.busy = false,
    this.action,
  });

  final String title;
  final String? body;
  final bool busy;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Cloth.paper,
        border: Border.all(color: const Color(0x5514233C)),
      ),
      child: SingleChildScrollView(
        padding:
            const EdgeInsets.fromLTRB(Space.xl, Space.xxxl, Space.xl, Space.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (busy)
              const Padding(
                padding: EdgeInsets.only(bottom: Space.lg),
                child: LinearProgressIndicator(
                  minHeight: 3,
                  color: Cloth.ink,
                  backgroundColor: Cloth.paperFold,
                ),
              ),
            Semantics(
              liveRegion: true,
              child: Text(
                title,
                style: text.titleMedium?.copyWith(color: Cloth.ink),
              ),
            ),
            if (body != null)
              Text(
                body!,
                style: text.bodyMedium?.copyWith(color: Cloth.ink),
              ),
            if (action != null) ...[
              const SizedBox(height: Space.lg),
              action!,
            ],
          ],
        ),
      ),
    );
  }
}

/// The pages of [store] under each other on a desk, for a tool that marks
/// them. Each drawn page is laid out at its own shape and handed to
/// [builder], with its size.
class DocumentPages extends StatefulWidget {
  const DocumentPages({
    super.key,
    required this.store,
    required this.builder,
    this.header,
    this.controller,
    this.onPage,
  });

  final PageStore store;
  final Widget Function(
    BuildContext context,
    int page,
    Size size,
    Widget picture,
  ) builder;
  final Widget? header;
  final DocumentPagesController? controller;

  /// Called with the page in the middle of the screen as it changes.
  final ValueChanged<int>? onPage;

  @override
  State<DocumentPages> createState() => _DocumentPagesState();
}

/// Moves [DocumentPages] to a page.
class DocumentPagesController {
  _DocumentPagesState? _pages;

  void show(int page) => _pages?._show(page);
}

class _DocumentPagesState extends State<DocumentPages> {
  final _scroll = ScrollController();
  final _header = GlobalKey();
  var _extent = 1.0;
  var _middle = 0;

  @override
  void initState() {
    super.initState();
    widget.controller?._pages = this;
    WidgetsBinding.instance.addPostFrameCallback((_) => _focus());
  }

  @override
  void dispose() {
    widget.controller?._pages = null;
    _scroll.dispose();
    super.dispose();
  }

  double get _headerHeight {
    final box = _header.currentContext?.findRenderObject();
    return box is RenderBox && box.hasSize ? box.size.height : 0;
  }

  void _focus() {
    if (!mounted || !_scroll.hasClients) return;
    final position = _scroll.position;
    final last = widget.store.pageCount - 1;
    int at(double y) => ((position.pixels + y - _headerHeight) / _extent)
        .floor()
        .clamp(0, last);
    widget.store.focus(at(0), lastVisible: at(position.viewportDimension - 1));
    final middle = at(position.viewportDimension / 2);
    if (middle != _middle) {
      _middle = middle;
      widget.onPage?.call(middle);
    }
  }

  void _show(int page) {
    if (!_scroll.hasClients) return;
    _scroll.jumpTo(
      (_headerHeight + page * _extent)
          .clamp(0, _scroll.position.maxScrollExtent),
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, box) {
          final width = box.maxWidth - 2 * Space.xl;
          _extent = width / widget.store.aspectRatio + Space.md;
          return NotificationListener<ScrollNotification>(
            onNotification: (_) {
              _focus();
              return false;
            },
            child: CustomScrollView(
              controller: _scroll,
              slivers: [
                SliverToBoxAdapter(
                  child: SizedBox(key: _header, child: widget.header),
                ),
                SliverFixedExtentList.builder(
                  itemExtent: _extent,
                  itemCount: widget.store.pageCount,
                  itemBuilder: (context, page) => Padding(
                    padding: const EdgeInsets.fromLTRB(
                        Space.xl, 0, Space.xl, Space.md),
                    child: StorePage(
                      store: widget.store,
                      page: page,
                      builder: (context, image, text) => Center(
                        child: AspectRatio(
                          aspectRatio: image.width / image.height,
                          child: LayoutBuilder(
                            builder: (context, box) => widget.builder(
                              context,
                              page,
                              box.biggest,
                              DecoratedBox(
                                position: DecorationPosition.foreground,
                                decoration: const BoxDecoration(
                                  border: Border.fromBorderSide(
                                    BorderSide(color: Color(0x5514233C)),
                                  ),
                                ),
                                child: RawImage(
                                  image: image,
                                  fit: BoxFit.fill,
                                  width: double.infinity,
                                  height: double.infinity,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SliverToBoxAdapter(child: SizedBox(height: Space.sm)),
              ],
            ),
          );
        },
      );
}
