import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../documents/viewer_backend.dart';
import '../src/rust/api/probe.dart';
import 'jacket.dart';
import 'page_grid.dart';

/// Small pictures of a PDF's pages, numbered from 1, for a grid of them.
///
/// They are drawn one at a time, and only those that are on screen. The ones
/// seen longest ago are let go when there are many.
class SmallPages extends ChangeNotifier {
  SmallPages._(this._viewer, this.path, this._width, PageImage first)
      : pageCount = first.pageCount {
    _images[1] = first;
  }

  /// Draws page 1 of [path], which tells how many pages there are. Throws
  /// [BridgeError] if it can't. Pages are [width] pixels wide.
  static Future<SmallPages> open(
    ViewerBackend viewer,
    String path, {
    required int width,
    required ViewerCancel cancel,
  }) async {
    final first = await viewer.render(
      path,
      page: 0,
      maxWidth: width,
      maxHeight: width * 2,
      cancel: cancel,
    );
    return SmallPages._(viewer, path, width, first);
  }

  final ViewerBackend _viewer;
  final String path;
  final int _width;
  final int pageCount;

  /// How many are kept in memory.
  static const _most = 90;

  final _images = <int, PageImage>{};
  final _failed = <int>{};

  /// How many places show each page.
  final _shown = <int, int>{};
  ViewerCancel? _drawing;
  var _disposed = false;

  /// Page [page], if it has been drawn.
  PageImage? image(int page) => _images[page];

  void _show(int page) {
    _shown[page] = (_shown[page] ?? 0) + 1;
    if (_images.remove(page) case final image?) _images[page] = image;
    _next();
  }

  void _hide(int page) {
    final places = (_shown[page] ?? 1) - 1;
    places == 0 ? _shown.remove(page) : _shown[page] = places;
  }

  Future<void> _next() async {
    if (_drawing != null || _disposed) return;
    final page = _shown.keys
        .where((page) => !_images.containsKey(page) && !_failed.contains(page))
        .firstOrNull;
    if (page == null) return;
    final cancel = _drawing = ViewerCancel();
    try {
      final image = await _viewer.render(
        path,
        page: page - 1,
        maxWidth: _width,
        maxHeight: _width * 2,
        cancel: cancel,
      );
      if (_disposed) return image.dispose();
      _images[page] = image;
    } on BridgeError {
      // It stays a blank page.
      _failed.add(page);
    }
    _drawing = null;
    if (_disposed) return;
    for (final old in _images.keys.toList()) {
      if (_images.length <= _most) break;
      if (!_shown.containsKey(old)) _images.remove(old)?.dispose();
    }
    notifyListeners();
    await _next();
  }

  @override
  void dispose() {
    _disposed = true;
    _drawing?.cancel();
    for (final image in _images.values) {
      image.dispose();
    }
    _images.clear();
    super.dispose();
  }
}

/// Page [page] of [pages], as large as fits in an upright page [width] wide.
class SmallPage extends StatefulWidget {
  const SmallPage(this.pages, this.page, {super.key});

  final SmallPages pages;
  final int page;

  @override
  State<SmallPage> createState() => _SmallPageState();
}

class _SmallPageState extends State<SmallPage> {
  PageImage? _source;

  /// A handle of its own: the pages may be let go first.
  ui.Image? _image;

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void didUpdateWidget(SmallPage old) {
    super.didUpdateWidget(old);
    if (old.pages == widget.pages && old.page == widget.page) return;
    _stop(old);
    _start();
  }

  @override
  void dispose() {
    _stop(widget);
    super.dispose();
  }

  void _start() {
    widget.pages.addListener(_changed);
    widget.pages._show(widget.page);
    _take();
  }

  void _stop(SmallPage from) {
    from.pages
      ..removeListener(_changed)
      .._hide(from.page);
    _image?.dispose();
    _image = null;
    _source = null;
  }

  void _take() {
    final source = widget.pages.image(widget.page);
    if (source == null || identical(source, _source)) return;
    _image?.dispose();
    _source = source;
    _image = source.image.clone();
  }

  void _changed() {
    if (mounted) setState(_take);
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    return FittedPage(
      aspectRatio:
          image == null ? DressedPage.pageAspect : image.width / image.height,
      child: image == null
          ? null
          : RawImage(
              image: image,
              fit: BoxFit.fill,
              width: double.infinity,
              height: double.infinity,
              filterQuality: FilterQuality.medium,
            ),
    );
  }
}
