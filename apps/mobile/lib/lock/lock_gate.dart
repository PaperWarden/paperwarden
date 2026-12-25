import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../theme/palette.dart';
import '../theme/tokens.dart';
import 'app_lock.dart';
import 'pin_pad.dart';

/// How to get back in without the PIN. iOS cannot clear one app's storage;
/// there, only deleting the app does.
String forgottenPinHelp(TargetPlatform platform) {
  final reset = platform == TargetPlatform.iOS
      ? 'Delete PaperWarden and install it again.'
      : "Clear PaperWarden's storage in your phone's settings.";
  return 'Forgot it? $reset That resets the app. Documents you saved are not '
      'in it and stay where they are.';
}

/// Watches the app come and go, for App Lock. It stands above [MaterialApp],
/// so that Back reaches it first: while the app is locked, Back leaves the
/// app instead of closing a screen behind the lock.
class LockGate extends ConsumerStatefulWidget {
  const LockGate({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<LockGate> createState() => _LockGateState();
}

class _LockGateState extends ConsumerState<LockGate>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final lock = ref.read(appLockProvider.notifier);
    switch (state) {
      case AppLifecycleState.paused || AppLifecycleState.hidden:
        lock.left();
      case AppLifecycleState.resumed:
        lock.returned();
      case AppLifecycleState.inactive || AppLifecycleState.detached:
        break;
    }
  }

  @override
  Future<bool> didPopRoute() async {
    if (!ref.read(appLockProvider).locked) return false;
    await SystemNavigator.pop();
    return true;
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Covers every screen and dialog while the app is locked. What is behind
/// keeps its state, but is not drawn, read out or focusable.
class LockCover extends ConsumerWidget {
  const LockCover({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final locked = ref.watch(appLockProvider.select((lock) => lock.locked));
    return Stack(
      fit: StackFit.expand,
      children: [
        Offstage(
          offstage: locked,
          child: ExcludeFocus(
            excluding: locked,
            child: TickerMode(enabled: !locked, child: child),
          ),
        ),
        if (locked) const LockScreen(),
      ],
    );
  }
}

class LockScreen extends ConsumerStatefulWidget {
  const LockScreen({super.key});

  @override
  ConsumerState<LockScreen> createState() => _LockScreenState();
}

class _LockScreenState extends ConsumerState<LockScreen> {
  AppLockNotifier get _lock => ref.read(appLockProvider.notifier);

  @override
  void initState() {
    super.initState();
    if (ref.read(appLockProvider).biometric) {
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _lock.unlockWithBiometric());
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final biometric = ref.watch(appLockProvider).biometric;
    return Material(
      color: palette.background,
      child: SafeArea(
        child: PinPad(
          title: 'PaperWarden is locked',
          message: 'Enter your PIN',
          wait: _lock.wait(),
          onPin: _lock.unlock,
          extra: Column(
            children: [
              if (biometric) ...[
                OutlinedButton.icon(
                  onPressed: _lock.unlockWithBiometric,
                  icon: const Icon(Icons.fingerprint),
                  label: const Text('Use fingerprint or face'),
                ),
                const SizedBox(height: Space.lg),
              ],
              Text(
                forgottenPinHelp(Theme.of(context).platform),
                textAlign: TextAlign.center,
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: palette.textSecondary),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
