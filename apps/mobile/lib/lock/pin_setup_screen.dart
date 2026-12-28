import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../theme/palette.dart';
import 'app_lock.dart';
import 'pin_pad.dart';

/// What [PinSetupScreen] is for.
enum PinTask { set, change, remove }

/// Sets, changes or removes the App Lock PIN: the current PIN first if there
/// is one, then the new one twice. Pops true once it is done.
class PinSetupScreen extends ConsumerStatefulWidget {
  const PinSetupScreen({super.key, required this.task});

  final PinTask task;

  @override
  ConsumerState<PinSetupScreen> createState() => _PinSetupScreenState();
}

class _PinSetupScreenState extends ConsumerState<PinSetupScreen> {
  String? _current;
  String? _first;
  var _differed = false;

  AppLockNotifier get _lock => ref.read(appLockProvider.notifier);

  void _done() => Navigator.of(context).pop(true);

  Future<PinResult?> _onCurrent(String pin) async {
    if (widget.task == PinTask.remove) {
      final result = await _lock.remove(pin);
      if (result.correct && mounted) _done();
      return result.correct ? null : result;
    }
    final result = await _lock.check(pin);
    if (!result.correct) return result;
    if (mounted) setState(() => _current = pin);
    return null;
  }

  Future<PinResult?> _onNew(String pin) async {
    final first = _first;
    if (first == null) {
      setState(() => _first = pin);
      return null;
    }
    if (first != pin) {
      setState(() {
        _first = null;
        _differed = true;
      });
      return null;
    }
    final result = await _lock.setPin(_current ?? '', pin);
    if (result.correct && mounted) _done();
    return result.correct ? null : result;
  }

  @override
  Widget build(BuildContext context) {
    final asksCurrent = widget.task != PinTask.set && _current == null;
    return Scaffold(
      backgroundColor: context.palette.background,
      appBar: AppBar(
        title: Text(switch (widget.task) {
          PinTask.set => 'Set a PIN',
          PinTask.change => 'Change PIN',
          PinTask.remove => 'Turn off App Lock',
        }),
      ),
      body: SafeArea(
        child: asksCurrent
            ? PinPad(
                key: const ValueKey('current'),
                title: 'Enter your current PIN',
                wait: _lock.wait(),
                onPin: _onCurrent,
              )
            : PinPad(
                key: ValueKey(_first == null ? 'new' : 'again'),
                title: _first == null ? 'Choose a PIN' : 'Enter it again',
                message: _first == null && _differed
                    ? "Those didn't match. Choose a PIN again."
                    : '$minPinDigits to $maxPinDigits digits. There is no way '
                        'to get a forgotten PIN back.',
                onPin: _onNew,
              ),
      ),
    );
  }
}
