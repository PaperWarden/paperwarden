// A drawn signature, as strokes of points, and what the core needs to draw
// it on a page (roadmap phase 10).
//
// The signature stays lines from the finger to the PDF: it is never turned
// into a picture, so nothing is decoded and it stays sharp at any zoom.

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import '../src/rust/api/transform.dart';

/// The most points a signature can hold over all its strokes, and the most
/// strokes: what the core accepts (core/crates/qpdf/src/sign.rs).
const maxSignaturePoints = 900;
const maxSignatureStrokes = 64;

/// Coordinates sent to the core are fractions in units of 1/[_full].
const _full = 65535;

/// The strokes a finger drew, in the pad's coordinates.
class DrawnSignature {
  const DrawnSignature(this.strokes);

  final List<List<Offset>> strokes;

  bool get isEmpty => strokes.every((stroke) => stroke.isEmpty);

  /// The smallest box holding every point, grown by [margin] each way so
  /// the pen's width fits; null if there are no points.
  Rect? bounds({double margin = 0}) {
    Rect? box;
    for (final stroke in strokes) {
      for (final point in stroke) {
        final dot = Rect.fromLTWH(point.dx, point.dy, 0, 0);
        box = box == null ? dot : box.expandToInclude(dot);
      }
    }
    if (box == null) return null;
    // A signature that is one straight line still needs some height.
    final grow = math.max(margin, 1.0);
    return box.inflate(grow);
  }

  /// Width over height of [bounds].
  double aspectRatio({double margin = 0}) {
    final box = bounds(margin: margin);
    if (box == null || box.height <= 0) return 3;
    return box.width / box.height;
  }
}

/// [points] with points dropped where the line stays within [tolerance] of
/// them (Ramer–Douglas–Peucker). The first and last points are always kept.
List<Offset> simplify(List<Offset> points, double tolerance) {
  if (points.length < 3) return List.of(points);
  final keep = List<bool>.filled(points.length, false);
  keep[0] = true;
  keep[points.length - 1] = true;
  final spans = <(int, int)>[(0, points.length - 1)];
  while (spans.isNotEmpty) {
    final (first, last) = spans.removeLast();
    var farthest = -1;
    var distance = tolerance;
    for (var i = first + 1; i < last; i++) {
      final d = _distanceToSegment(points[i], points[first], points[last]);
      if (d > distance) {
        distance = d;
        farthest = i;
      }
    }
    if (farthest >= 0) {
      keep[farthest] = true;
      spans
        ..add((first, farthest))
        ..add((farthest, last));
    }
  }
  return [
    for (var i = 0; i < points.length; i++)
      if (keep[i]) points[i],
  ];
}

double _distanceToSegment(Offset point, Offset a, Offset b) {
  final ab = b - a;
  final length = ab.distanceSquared;
  if (length == 0) return (point - a).distance;
  final t = (((point - a).dx * ab.dx + (point - a).dy * ab.dy) / length)
      .clamp(0.0, 1.0);
  return (point - (a + ab * t)).distance;
}

/// [signature]'s strokes, simplified just enough to fit what the core
/// accepts, or null if there are too many strokes.
List<List<Offset>>? fitted(DrawnSignature signature) {
  final strokes = [
    for (final stroke in signature.strokes)
      if (stroke.isNotEmpty) stroke,
  ];
  if (strokes.isEmpty || strokes.length > maxSignatureStrokes) return null;
  var tolerance = 0.25;
  while (true) {
    final simple = [for (final stroke in strokes) simplify(stroke, tolerance)];
    final total = simple.fold<int>(0, (sum, stroke) => sum + stroke.length);
    // Every stroke keeps at least its ends, so this always ends.
    if (total <= maxSignaturePoints || tolerance > 1e6) return simple;
    tolerance *= 1.5;
  }
}

/// Where a signature goes on a page as shown, as fractions of its width
/// and height from the top-left corner.
class SignaturePlace {
  const SignaturePlace(this.left, this.top, this.width, this.height);

  final double left;
  final double top;
  final double width;
  final double height;

  Rect toRect(Size page) => Rect.fromLTWH(
        left * page.width,
        top * page.height,
        width * page.width,
        height * page.height,
      );
}

int _unit(double fraction) => (fraction.clamp(0.0, 1.0) * _full).round();

/// What the core needs to draw [signature] at [place] on [page] (from 1),
/// or null if it can't hold it. Points are measured inside [bounds] with
/// [margin], so the signature fills its place as it filled the pad.
PdfSignature? signatureFor(
  DrawnSignature signature, {
  required int page,
  required SignaturePlace place,
  required PdfInk ink,
  double margin = 0,
}) {
  final strokes = fitted(signature);
  final box = signature.bounds(margin: margin);
  if (strokes == null || box == null) return null;
  // Rounding must not reach past the page's right or bottom edge.
  final x = _unit(place.left);
  final y = _unit(place.top);
  final width = math.min(_unit(place.width), _full - x);
  final height = math.min(_unit(place.height), _full - y);
  if (width <= 0 || height <= 0) return null;
  final points = <int>[];
  for (final stroke in strokes) {
    for (final point in stroke) {
      points
        ..add(_unit((point.dx - box.left) / box.width))
        ..add(_unit((point.dy - box.top) / box.height));
    }
  }
  return PdfSignature(
    page: page,
    x: x,
    y: y,
    width: width,
    height: height,
    ink: ink,
    strokeLengths:
        Uint16List.fromList([for (final stroke in strokes) stroke.length]),
    points: Uint16List.fromList(points),
  );
}
