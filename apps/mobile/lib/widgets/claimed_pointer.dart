import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

/// Takes the first finger that touches [child] for itself, at once, so a
/// list around it doesn't scroll instead, and reports where it goes: as it
/// starts ([onDown]), each move ([onMove], with the step and the position)
/// and as it lifts ([onUp]). Other fingers are ignored while it is down.
class ClaimedPointer extends StatefulWidget {
  const ClaimedPointer({
    super.key,
    required this.child,
    this.onDown,
    this.onMove,
    this.onUp,
    this.enabled = true,
  });

  final Widget child;
  final void Function(Offset position)? onDown;
  final void Function(Offset delta, Offset position)? onMove;
  final void Function(Offset position)? onUp;
  final bool enabled;

  @override
  State<ClaimedPointer> createState() => _ClaimedPointerState();
}

class _ClaimedPointerState extends State<ClaimedPointer> {
  int? _pointer;

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return widget.child;
    return RawGestureDetector(
      behavior: HitTestBehavior.opaque,
      gestures: {
        // Wins the gesture arena as the finger lands: nothing else, the
        // list's scrolling included, gets this finger.
        EagerGestureRecognizer:
            GestureRecognizerFactoryWithHandlers<EagerGestureRecognizer>(
          EagerGestureRecognizer.new,
          (_) {},
        ),
      },
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (event) {
          if (_pointer != null) return;
          _pointer = event.pointer;
          widget.onDown?.call(event.localPosition);
        },
        onPointerMove: (event) {
          if (event.pointer != _pointer) return;
          widget.onMove?.call(event.localDelta, event.localPosition);
        },
        onPointerUp: (event) {
          if (event.pointer != _pointer) return;
          _pointer = null;
          widget.onUp?.call(event.localPosition);
        },
        onPointerCancel: (event) {
          if (event.pointer == _pointer) _pointer = null;
        },
        child: widget.child,
      ),
    );
  }
}
