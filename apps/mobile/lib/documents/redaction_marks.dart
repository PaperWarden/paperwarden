import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter/foundation.dart';

import '../src/rust/api/transform.dart';

/// `paperwarden_qpdf::MAX_REDACTIONS`.
const maxRedactions = 256;

/// `paperwarden_qpdf::MAX_REDACTED_PAGES`.
const maxRedactedPages = 100;

const _full = 65535;

/// The boxes to redact, in the order they were drawn. Each is on a page
/// (from 1), in fractions of the page as shown: (0, 0) is its top-left
/// corner and (1, 1) its bottom-right.
class RedactionMarks extends ChangeNotifier {
  final _boxes = <(int, Rect)>[];

  /// How many boxes there are.
  int get count => _boxes.length;

  bool get isEmpty => _boxes.isEmpty;

  /// The pages with boxes, in order.
  List<int> get pages =>
      {for (final (page, _) in _boxes) page}.toList()..sort();

  /// The boxes on [page], in the order they were drawn.
  List<Rect> on(int page) => [
        for (final (on, box) in _boxes)
          if (on == page) box,
      ];

  /// Adds [box] on [page], within the page. `false`, and nothing added, if
  /// there are as many boxes, or pages with boxes, as one redaction can
  /// hold.
  bool add(int page, Rect box) {
    final onNewPage = !pages.contains(page);
    if (count >= maxRedactions ||
        (onNewPage && pages.length >= maxRedactedPages)) {
      return false;
    }
    final unit = Offset.zero & const Size(1, 1);
    _boxes.add((page, box.intersect(unit)));
    notifyListeners();
    return true;
  }

  /// Adds a box for each of [boxes] on its page, leaving out any already
  /// there. Whether all of them fitted ([add]).
  bool addAll(Iterable<(int, Rect)> boxes) {
    final here = _boxes.toSet();
    for (final (page, box) in boxes) {
      if (here.add((page, box)) && !add(page, box)) return false;
    }
    return true;
  }

  /// The box drawn last, and its page.
  (int, Rect)? get last => _boxes.lastOrNull;

  /// Gives the box drawn last another size, within its page.
  void resizeLast(Rect box) {
    final page = _boxes.removeLast().$1;
    _boxes.add((page, box.intersect(Offset.zero & const Size(1, 1))));
    notifyListeners();
  }

  /// Removes the last-drawn box on [page] that holds [point], or is no
  /// further than [slop] from it. Whether one did.
  bool removeAt(int page, Offset point, {Offset slop = Offset.zero}) {
    for (var i = _boxes.length - 1; i >= 0; i--) {
      final (on, box) = _boxes[i];
      final target = Rect.fromLTRB(
        box.left - slop.dx,
        box.top - slop.dy,
        box.right + slop.dx,
        box.bottom + slop.dy,
      );
      if (on == page && target.contains(point)) {
        _boxes.removeAt(i);
        notifyListeners();
        return true;
      }
    }
    return false;
  }

  /// Removes the last box drawn.
  void undo() {
    if (_boxes.isEmpty) return;
    _boxes.removeLast();
    notifyListeners();
  }

  /// The boxes for the bridge. Each is rounded outward, so it never covers
  /// less than was drawn, and kept on the page.
  PdfRedaction toRedaction() {
    final pages = <int>[];
    final areas = <int>[];
    int down(double fraction) => (fraction * _full).floor().clamp(0, _full - 1);
    int up(double fraction) => (fraction * _full).ceil().clamp(0, _full);
    for (final (page, box) in _boxes) {
      final left = down(box.left);
      final top = down(box.top);
      final right = math.max(up(box.right), left + 1);
      final bottom = math.max(up(box.bottom), top + 1);
      pages.add(page);
      areas.addAll([left, top, right - left, bottom - top]);
    }
    return PdfRedaction(
      pages: Uint32List.fromList(pages),
      areas: Uint16List.fromList(areas),
    );
  }
}
