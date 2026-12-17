import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/signature_ink.dart';
import 'package:paperwarden/src/rust/api/transform.dart';

void main() {
  test('simplifying keeps the ends and the corners', () {
    final line = [for (var x = 0; x <= 100; x++) Offset(x.toDouble(), 0)];
    expect(simplify(line, 0.5), [const Offset(0, 0), const Offset(100, 0)]);
    final corner = [
      ...line,
      for (var y = 1; y <= 50; y++) Offset(100, y.toDouble()),
    ];
    expect(simplify(corner, 0.5),
        [const Offset(0, 0), const Offset(100, 0), const Offset(100, 50)]);
    expect(simplify([const Offset(1, 1)], 10), [const Offset(1, 1)]);
  });

  test('a long scribble is simplified to fit, never more than needed', () {
    final scribble = [
      for (var i = 0; i < 5000; i++)
        Offset(i / 10, 20 + 15 * (i % 7) / 7 + (i % 13)),
    ];
    final strokes = fitted(DrawnSignature([scribble]))!;
    final total = strokes.fold<int>(0, (n, s) => n + s.length);
    expect(total, lessThanOrEqualTo(maxSignaturePoints));
    expect(total, greaterThan(maxSignaturePoints ~/ 4));
    expect(strokes.single.first, scribble.first);
    expect(strokes.single.last, scribble.last);

    final small = [const Offset(0, 0), const Offset(5, 9), const Offset(9, 0)];
    expect(fitted(DrawnSignature([small])), [small]);
  });

  test('too many strokes, or none, cannot be signed', () {
    final dots = [
      for (var i = 0; i <= maxSignatureStrokes; i++) [Offset(i * 1.0, 0)],
    ];
    expect(fitted(DrawnSignature(dots)), isNull);
    expect(fitted(const DrawnSignature([[]])), isNull);
  });

  test('points are measured inside the signature, placement on the page', () {
    const drawn = DrawnSignature([
      [Offset(10, 10), Offset(110, 60)],
      [Offset(60, 35)],
    ]);
    expect(drawn.aspectRatio(), closeTo(102 / 52, 1e-9));
    final signature = signatureFor(
      drawn,
      page: 2,
      place: const SignaturePlace(0.5, 0.75, 0.25, 0.1),
      ink: PdfInk.black,
    )!;
    expect(signature.page, 2);
    expect(signature.ink, PdfInk.black);
    expect((signature.x, signature.y), (32768, 49151));
    expect((signature.width, signature.height), (16384, 6554));
    expect(signature.strokeLengths, [2, 1]);
    // One point in from the box's corners (the box is grown by a point),
    // and the middle dot in the middle.
    expect(signature.points[0], (65535 / 102).round());
    expect(signature.points[3], (65535 * 51 / 52).round());
    expect(signature.points[4], 32768);
    expect(signature.points[5], 32768);
  });

  test('rounding never reaches past the page', () {
    const drawn = DrawnSignature([
      [Offset(0, 0), Offset(10, 10)],
    ]);
    final signature = signatureFor(
      drawn,
      page: 1,
      place: const SignaturePlace(0.9, 0.9, 0.1000001, 0.1000001),
      ink: PdfInk.blue,
    )!;
    expect(signature.x + signature.width, lessThanOrEqualTo(65535));
    expect(signature.y + signature.height, lessThanOrEqualTo(65535));
    expect(
      signatureFor(drawn,
          page: 1,
          place: const SignaturePlace(1, 0, 0.2, 0.2),
          ink: PdfInk.blue),
      isNull,
    );
  });
}
