// The first pages shown in lists (ADR-0009): drawn from the file each time the
// app runs, through a private copy that is deleted at once, and kept in memory
// only. Nothing about them is stored.

import 'dart:collection';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../documents/document_picker.dart';
import '../documents/viewer_backend.dart';
import '../screens/viewer_screen.dart'
    show documentPickerProvider, viewerBackendProvider;
import '../src/rust/api/document.dart' show RefusalReason;
import '../widgets/jacket.dart';
import 'library.dart';

/// What a look at a remembered file gave.
class PaperPicture {
  PaperPicture({this.size, this.pages, this.image, this.locked = false});

  /// The file's size in bytes; null if it could not be read, as when it was
  /// deleted.
  final int? size;

  /// How many pages it has; null if it could not be drawn, as with a password.
  final int? pages;
  final ui.Image? image;

  /// Whether it only opens with a password.
  final bool locked;
}

final paperPicturesProvider = Provider<PaperPictures>((ref) {
  final pictures = PaperPictures(
    ref.watch(documentPickerProvider),
    ref.watch(viewerBackendProvider),
  );
  ref.onDispose(pictures.dispose);
  return pictures;
});

/// Draws first pages one at a time, so that whatever the user does next never
/// waits for more than one.
class PaperPictures {
  PaperPictures(this._picker, this._viewer);

  final DocumentPicker _picker;
  final ViewerBackend _viewer;

  /// How many are kept in memory.
  static const _most = 60;

  final _known = <String, PaperPicture?>{};
  final _waiting = Queue<_Wanted>();
  ViewerCancel? _drawing;
  var _disposed = false;

  static String _key(LibraryDocument document, int width) =>
      '${document.id}/${document.usedAt}/$width';

  /// The picture drawn before, if there is one.
  PaperPicture? known(LibraryDocument document, int width) =>
      _known[_key(document, width)];

  bool isKnown(LibraryDocument document, int width) =>
      _known.containsKey(_key(document, width));

  /// Asks for [document]'s first page, [width] pixels wide. [done] is called
  /// once it is known, unless [wanted] says it is no longer needed by then.
  void ask(
    LibraryDocument document,
    int width, {
    required bool Function() wanted,
    required VoidCallback done,
  }) {
    _waiting.add(_Wanted(document, width, wanted, done));
    _next();
  }

  Future<void> _next() async {
    if (_drawing != null || _disposed) return;
    _Wanted? next;
    while (_waiting.isNotEmpty && next == null) {
      final first = _waiting.removeFirst();
      if (!first.wanted()) continue;
      if (isKnown(first.document, first.width)) {
        first.done();
      } else {
        next = first;
      }
    }
    if (next == null) return;
    final cancel = _drawing = ViewerCancel();
    final picture = await _draw(next, cancel);
    _drawing = null;
    if (_disposed) {
      picture?.image?.dispose();
      return;
    }
    _known[_key(next.document, next.width)] = picture;
    if (_known.length > _most) {
      // Whoever shows it holds a handle of its own.
      _known.remove(_known.keys.first)?.image?.dispose();
    }
    if (next.wanted()) next.done();
    await _next();
  }

  Future<PaperPicture?> _draw(_Wanted next, ViewerCancel cancel) async {
    final copy = await _picker.openKept(next.document.address);
    if (copy is! PickedPdf) return PaperPicture();
    try {
      final page = await _viewer.render(
        copy.path,
        page: 0,
        maxWidth: next.width,
        maxHeight: next.width * 2,
        cancel: cancel,
      );
      return PaperPicture(
        size: copy.size,
        pages: page.pageCount,
        image: page.image,
      );
    } on Object {
      return PaperPicture(
        size: copy.size,
        locked: await _locked(copy.path, cancel),
      );
    } finally {
      copy.release();
    }
  }

  Future<bool> _locked(String path, ViewerCancel cancel) async {
    try {
      final check = await _viewer.check(path, cancel);
      return check.refusal == RefusalReason.passwordRequired;
    } on Object {
      return false;
    }
  }

  void dispose() {
    _disposed = true;
    _drawing?.cancel();
    _waiting.clear();
    for (final picture in _known.values) {
      picture?.image?.dispose();
    }
    _known.clear();
  }
}

class _Wanted {
  const _Wanted(this.document, this.width, this.wanted, this.done);

  final LibraryDocument document;
  final int width;
  final bool Function() wanted;
  final VoidCallback done;
}

/// Hands [document]'s first page to [builder] once it is drawn. Only a screen
/// the user is looking at asks for one.
class PaperPictureOf extends ConsumerStatefulWidget {
  const PaperPictureOf(
    this.document, {
    super.key,
    required this.width,
    required this.builder,
  });

  final LibraryDocument document;
  final double width;
  final Widget Function(
    BuildContext context,
    PaperPicture? picture,
    ui.Image? image,
  ) builder;

  @override
  ConsumerState<PaperPictureOf> createState() => _PaperPictureOfState();
}

class _PaperPictureOfState extends ConsumerState<PaperPictureOf> {
  PaperPicture? _picture;
  ui.Image? _image;
  var _asked = false;

  int get _pixels =>
      (widget.width * MediaQuery.devicePixelRatioOf(context)).round();

  bool get _looking => mounted && (ModalRoute.of(context)?.isCurrent ?? true);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _ask();
  }

  @override
  void didUpdateWidget(PaperPictureOf old) {
    super.didUpdateWidget(old);
    if (old.document.id != widget.document.id ||
        old.document.usedAt != widget.document.usedAt) {
      if (old.document.id != widget.document.id) _clear();
      _asked = false;
      _ask();
    }
  }

  void _ask() {
    if (_asked || !_looking) return;
    final pictures = ref.read(paperPicturesProvider);
    final document = widget.document;
    final pixels = _pixels;
    if (pictures.isKnown(document, pixels)) {
      _take(pictures.known(document, pixels));
      return;
    }
    _asked = true;
    pictures.ask(
      document,
      pixels,
      wanted: () {
        final wanted = mounted &&
            widget.document.id == document.id &&
            (ModalRoute.of(context)?.isCurrent ?? true);
        // Asked again when the user comes back to this screen.
        if (!wanted) _asked = false;
        return wanted;
      },
      done: () => setState(() => _take(pictures.known(document, pixels))),
    );
  }

  void _take(PaperPicture? picture) {
    _clear();
    _picture = picture;
    _image = picture?.image?.clone();
  }

  void _clear() {
    _image?.dispose();
    _image = null;
    _picture = null;
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      widget.builder(context, _picture, _image);
}

/// Width over height of [image], or of A4 before there is one.
double aspectOfImage(ui.Image? image) =>
    image == null ? DressedPage.pageAspect : image.width / image.height;
