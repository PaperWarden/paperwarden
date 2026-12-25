import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/redaction_marks.dart';

void main() {
  test('finds are added once, up to what one redaction holds', () {
    final marks = RedactionMarks();
    const box = Rect.fromLTRB(0.1, 0.1, 0.2, 0.2);
    expect(marks.addAll([(1, box), (2, box), (1, box)]), isTrue);
    expect(marks.addAll([(1, box)]), isTrue);
    expect(marks.count, 2);
    final many = [for (var page = 3; page < 200; page++) (page, box)];
    expect(marks.addAll(many), isFalse);
    expect(marks.pages, hasLength(maxRedactedPages));
  });

  test('boxes are kept per page, in the order drawn', () {
    final marks = RedactionMarks();
    expect(marks.isEmpty, isTrue);
    marks.add(3, const Rect.fromLTRB(0.1, 0.1, 0.2, 0.2));
    marks.add(1, const Rect.fromLTRB(0.5, 0.5, 0.6, 0.6));
    marks.add(3, const Rect.fromLTRB(0.3, 0.3, 0.4, 0.4));
    expect(marks.count, 3);
    expect(marks.pages, [1, 3]);
    expect(marks.on(3), [
      const Rect.fromLTRB(0.1, 0.1, 0.2, 0.2),
      const Rect.fromLTRB(0.3, 0.3, 0.4, 0.4),
    ]);
    expect(marks.on(2), isEmpty);

    // A tap takes away the last box drawn under it; undo the last drawn.
    expect(marks.removeAt(3, const Offset(0.15, 0.15)), isTrue);
    expect(marks.removeAt(3, const Offset(0.9, 0.9)), isFalse);
    expect(marks.on(3), [const Rect.fromLTRB(0.3, 0.3, 0.4, 0.4)]);
    marks.undo();
    expect(marks.pages, [1]);
  });

  test('a box is kept on its page', () {
    final marks = RedactionMarks()
      ..add(1, const Rect.fromLTRB(-0.5, 0.9, 0.5, 1.5));
    expect(marks.on(1), [const Rect.fromLTRB(0, 0.9, 0.5, 1)]);
  });

  test('a redaction holds so many boxes on so many pages', () {
    final marks = RedactionMarks();
    for (var page = 1; page <= maxRedactedPages; page++) {
      expect(marks.add(page, const Rect.fromLTRB(0, 0, 0.1, 0.1)), isTrue);
    }
    expect(marks.add(maxRedactedPages + 1, const Rect.fromLTRB(0, 0, 1, 1)),
        isFalse);
    while (marks.count < maxRedactions) {
      expect(marks.add(1, const Rect.fromLTRB(0, 0, 0.1, 0.1)), isTrue);
    }
    expect(marks.add(1, const Rect.fromLTRB(0, 0, 0.1, 0.1)), isFalse);
    expect(marks.count, maxRedactions);
  });

  test('boxes go to the bridge rounded outward, on the page', () {
    final marks = RedactionMarks()
      ..add(2, const Rect.fromLTRB(0.25, 0.5, 0.5, 0.75))
      ..add(1, const Rect.fromLTRB(0, 0, 1, 1))
      // Thinner than a unit: still one wide.
      ..add(1, const Rect.fromLTRB(1, 0.5, 1, 0.5));
    final redaction = marks.toRedaction();
    expect(redaction.pages, [2, 1, 1]);
    expect(redaction.areas, [
      16383, 32767, 16385, 16385, // floor down, ceil up
      0, 0, 65535, 65535,
      65534, 32767, 1, 1,
    ]);
  });
}
