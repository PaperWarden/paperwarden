import 'dart:async';

import 'package:flutter/material.dart';

import '../src/rust/api/settings.dart' show PinResult;
import '../theme/palette.dart';
import '../theme/tokens.dart';
import 'app_lock.dart' show maxPinDigits, minPinDigits;

/// Asks for a PIN on its own keypad, so no keyboard app sees it.
///
/// [onPin] says whether the PIN was accepted. After a wrong one the pad
/// clears, says so, and waits as long as it is told to.
class PinPad extends StatefulWidget {
  const PinPad({
    super.key,
    required this.title,
    this.message,
    required this.onPin,
    this.wait = 0,
    this.extra,
  });

  final String title;
  final String? message;

  /// Null if there is nothing to say about the PIN, because it was accepted.
  final Future<PinResult?> Function(String pin) onPin;

  /// Seconds to wait before the first try.
  final int wait;

  /// Shown under the keypad.
  final Widget? extra;

  @override
  State<PinPad> createState() => _PinPadState();
}

class _PinPadState extends State<PinPad> {
  var _pin = '';
  var _busy = false;
  var _wrong = false;
  late int _wait = widget.wait;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _countDown();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _countDown() {
    _timer?.cancel();
    if (_wait <= 0) return;
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      setState(() => _wait--);
      if (_wait <= 0) timer.cancel();
    });
  }

  Future<void> _submit() async {
    setState(() => _busy = true);
    PinResult? result;
    try {
      result = await widget.onPin(_pin);
    } on Object {
      result = const PinResult(correct: false, waitSeconds: 0);
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _pin = '';
      _wrong = result != null && !result.correct;
      _wait = result?.waitSeconds ?? 0;
    });
    _countDown();
  }

  String get _status {
    if (_wait > 0) {
      final time = _wait >= 60
          ? '${(_wait / 60).ceil()} min'
          : '$_wait second${_wait == 1 ? '' : 's'}';
      return 'Too many wrong PINs. Try again in $time.';
    }
    if (_busy) return 'Checking…';
    if (_wrong && _pin.isEmpty) return "That PIN isn't right.";
    return widget.message ?? '';
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    final open = !_busy && _wait <= 0;
    Widget key(String digit) => _Key(
          label: digit,
          onTap: open && _pin.length < maxPinDigits
              ? () => setState(() => _pin += digit)
              : null,
          child: Text(digit, style: text.headlineSmall),
        );
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(Space.lg),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 320),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Semantics(
                header: true,
                child: Text(
                  widget.title,
                  textAlign: TextAlign.center,
                  style: text.titleLarge,
                ),
              ),
              const SizedBox(height: Space.sm),
              Semantics(
                liveRegion: _wrong || _wait > 0,
                child: Text(
                  _status,
                  textAlign: TextAlign.center,
                  style: text.bodyMedium?.copyWith(
                    color: (_wrong && _pin.isEmpty) || _wait > 0
                        ? palette.accent
                        : palette.textSecondary,
                  ),
                ),
              ),
              const SizedBox(height: Space.lg),
              Semantics(
                label: '${_pin.length} digits entered',
                child: SizedBox(
                  height: 16,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      for (var i = 0; i < _pin.length; i++)
                        Container(
                          width: 12,
                          height: 12,
                          margin: const EdgeInsets.symmetric(horizontal: 4),
                          decoration: BoxDecoration(
                            color: palette.text,
                            shape: BoxShape.circle,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: Space.lg),
              for (final row in ['123', '456', '789'])
                Row(children: [for (final digit in row.split('')) key(digit)]),
              Row(children: [
                _Key(
                  label: 'Delete',
                  onTap: open && _pin.isNotEmpty
                      ? () => setState(
                            () => _pin = _pin.substring(0, _pin.length - 1),
                          )
                      : null,
                  child: const Icon(Icons.backspace_outlined),
                ),
                key('0'),
                _Key(
                  label: 'OK',
                  onTap: open && _pin.length >= minPinDigits ? _submit : null,
                  child: const Icon(Icons.check),
                ),
              ]),
              if (widget.extra != null) ...[
                const SizedBox(height: Space.lg),
                widget.extra!,
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _Key extends StatelessWidget {
  const _Key({required this.label, required this.onTap, required this.child});

  final String label;
  final VoidCallback? onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.all(Space.xs),
        child: Semantics(
          button: true,
          enabled: onTap != null,
          label: label,
          excludeSemantics: true,
          onTap: onTap,
          child: Material(
            color: palette.surface,
            borderRadius: BorderRadius.circular(Radii.control),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onTap,
              child: SizedBox(
                height: 60,
                child: Center(
                  child:
                      Opacity(opacity: onTap == null ? 0.4 : 1, child: child),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
