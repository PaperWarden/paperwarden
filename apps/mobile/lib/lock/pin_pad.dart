import 'dart:async';

import 'package:flutter/material.dart';

import '../src/rust/api/settings.dart' show PinResult;
import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/paper.dart';
import '../widgets/screens.dart';
import '../widgets/shapes.dart';
import 'app_lock.dart' show maxPinDigits, minPinDigits;

/// A sheet that asks for a PIN on its own keypad, so no keyboard app sees it.
/// Each digit sews on a button.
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
    this.help,
    this.extra,
    this.leading = Leading.back,
  });

  final String title;
  final String? message;

  /// Null if there is nothing to say about the PIN, because it was accepted.
  final Future<PinResult?> Function(String pin) onPin;

  /// Seconds to wait before the first try.
  final int wait;

  /// What to do about a forgotten PIN: shown after a wrong one.
  final String? help;

  /// Another way in, under the digits.
  final Widget? extra;
  final Leading leading;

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

  String get _time {
    if (_wait >= 60) {
      final minutes = (_wait / 60).ceil();
      return '$minutes minute${minutes == 1 ? '' : 's'}';
    }
    return '$_wait second${_wait == 1 ? '' : 's'}';
  }

  @override
  Widget build(BuildContext context) {
    final waiting = _wait > 0;
    final wrong = _wrong && _pin.isEmpty;
    final open = !_busy && !waiting;
    final message = _busy ? 'Checking…' : widget.message ?? '';
    return SheetScreen(
      title: waiting ? 'Too many wrong PINs' : widget.title,
      leading: widget.leading,
      above: _Keypad(
        onDigit: open && _pin.length < maxPinDigits
            ? (digit) => setState(() => _pin += digit)
            : null,
        onDelete: open && _pin.isNotEmpty
            ? () => setState(() => _pin = _pin.substring(0, _pin.length - 1))
            : null,
        onOk: open && _pin.length >= minPinDigits ? _submit : null,
      ),
      children: [
        if (waiting)
          Semantics(liveRegion: true, child: Text('Try again in $_time.'))
        else if (wrong && !_busy)
          const Mistake('Wrong PIN. Try again.', top: 0, large: true)
        else
          Text(message),
        const SizedBox(height: Space.xl),
        _Buttons(_pin.length),
        if (widget.extra != null && !waiting) ...[
          const SizedBox(height: Space.sm),
          widget.extra!,
        ],
        if (widget.help != null && (waiting || wrong)) Hint(widget.help!),
      ],
    );
  }
}

/// One button for each digit typed.
class _Buttons extends StatelessWidget {
  const _Buttons(this.count);

  final int count;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    return Semantics(
      label: '$count digits entered',
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 24),
        child: Wrap(
          spacing: Space.md,
          runSpacing: Space.sm,
          children: [
            for (var i = 0; i < count; i++)
              TweenAnimationBuilder<double>(
                key: ValueKey(i),
                tween: Tween(begin: 0.4, end: 1),
                duration: Motion.of(context, Motion.quick),
                curve: Curves.easeOut,
                builder: (context, scale, child) =>
                    Transform.scale(scale: scale, child: child),
                child: CustomPaint(
                  size: const Size.square(24),
                  painter: CoatButtonPainter(
                    color: palette.text,
                    holes: palette.background,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Twelve ruled keys across the bottom of the sheet.
class _Keypad extends StatelessWidget {
  const _Keypad({
    required this.onDigit,
    required this.onDelete,
    required this.onOk,
  });

  final ValueChanged<String>? onDigit;
  final VoidCallback? onDelete;
  final VoidCallback? onOk;

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    // A low screen keeps room for the title above.
    final height =
        ((MediaQuery.sizeOf(context).height - 300) / 4).clamp(tapTarget, 76.0);
    final line = BorderSide(color: palette.line);
    Widget key(int column, String label, VoidCallback? onTap, Widget child,
        {Color? color}) {
      return Expanded(
        child: Semantics(
          button: true,
          enabled: onTap != null,
          label: label,
          excludeSemantics: true,
          onTap: onTap,
          child: Material(
            color: color ?? (onTap == null ? palette.tint : palette.background),
            child: InkWell(
              onTap: onTap,
              child: Container(
                height: height,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  border: Border(
                    top: line,
                    left: column == 0 ? BorderSide.none : line,
                  ),
                ),
                child: child,
              ),
            ),
          ),
        ),
      );
    }

    Widget digit(int column, String digit) => key(
          column,
          digit,
          onDigit == null ? null : () => onDigit!(digit),
          Text(
            digit,
            textScaler:
                MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.5),
            style: text.headlineLarge?.copyWith(
              fontWeight: FontWeight.w700,
              color: onDigit == null ? palette.textSecondary : palette.text,
            ),
          ),
        );
    return Material(
      color: palette.background,
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final row in const ['123', '456', '789'])
              Row(
                children: [
                  for (var i = 0; i < 3; i++) digit(i, row[i]),
                ],
              ),
            Row(
              children: [
                key(
                  0,
                  'Delete',
                  onDelete,
                  Icon(
                    Icons.backspace_outlined,
                    color:
                        onDelete == null ? palette.textSecondary : palette.text,
                  ),
                ),
                digit(1, '0'),
                key(
                  2,
                  'OK',
                  onOk,
                  color: onOk == null ? palette.tint : palette.fill,
                  Text(
                    'OK',
                    textScaler: MediaQuery.textScalerOf(context)
                        .clamp(maxScaleFactor: 1.5),
                    style: text.titleLarge?.copyWith(
                      color:
                          onOk == null ? palette.textSecondary : palette.onFill,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
