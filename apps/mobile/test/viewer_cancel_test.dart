import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/documents/viewer_backend.dart';

void main() {
  test('cancel stops the call that is running, not one that has ended', () {
    final cancel = ViewerCancel();
    final stopped = <String>[];
    final release = cancel.onCancel(() => stopped.add('first'));
    release();
    cancel.onCancel(() => stopped.add('second'));

    cancel.cancel();
    cancel.cancel();
    expect(stopped, ['second']);
  });

  test('a call that starts after the cancel is stopped at once', () {
    final cancel = ViewerCancel()..cancel();
    var stopped = false;
    final release = cancel.onCancel(() => stopped = true);
    expect(stopped, isTrue);
    release();
  });

  test('a call may take itself off while it is being stopped', () {
    final cancel = ViewerCancel();
    final stopped = <String>[];
    late final void Function() release;
    release = cancel.onCancel(() {
      stopped.add('first');
      release();
    });
    cancel.onCancel(() => stopped.add('second'));

    cancel.cancel();
    expect(stopped, ['first', 'second']);
  });
}
