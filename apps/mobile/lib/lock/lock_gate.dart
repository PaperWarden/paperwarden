import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../theme/palette.dart';
import '../theme/tokens.dart';
import '../widgets/paper.dart';
import '../widgets/screens.dart';
import '../widgets/shapes.dart';
import 'app_lock.dart';
import 'pin_pad.dart';

/// How to get back in without the PIN. iOS cannot clear one app's storage;
/// there, only deleting the app does.
String forgottenPinHelp(TargetPlatform platform) {
  final reset = platform == TargetPlatform.iOS
      ? 'Delete PaperWarden and install it again.'
      : "Clear PaperWarden's storage in your phone's settings.";
  return 'Forgot it? $reset That resets the app. Papers you saved '
      'elsewhere stay where they are.';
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

/// The jacket over everything, with the badge to touch; or the keypad, where
/// fingerprint and face unlock are off.
///
/// It stands above the app's Navigator, so nothing here may need an Overlay.
class LockScreen extends ConsumerStatefulWidget {
  const LockScreen({super.key});

  @override
  ConsumerState<LockScreen> createState() => _LockScreenState();
}

class _LockScreenState extends ConsumerState<LockScreen> {
  var _pin = false;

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
    final biometric = ref.watch(appLockProvider).biometric;
    if (biometric && !_pin) return _jacket(context);
    return PinPad(
      title: 'Enter your PIN',
      message: 'PaperWarden is locked',
      wait: _lock.wait(),
      onPin: _lock.unlock,
      leading: Leading.none,
      help: forgottenPinHelp(Theme.of(context).platform),
      extra: biometric
          ? LinkButton(
              'Use fingerprint or face',
              onPressed: () {
                setState(() => _pin = false);
                _lock.unlockWithBiometric();
              },
              alignment: Alignment.centerLeft,
            )
          : null,
    );
  }

  Widget _jacket(BuildContext context) {
    final palette = context.palette;
    final text = Theme.of(context).textTheme;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlayStyle(palette, jacket: true).copyWith(
        // The paper above the jacket is light, day and night.
        statusBarIconBrightness: Brightness.dark,
        statusBarBrightness: Brightness.light,
      ),
      child: Material(
        color: palette.jacket,
        child: LayoutBuilder(
          builder: (context, box) {
            final x = box.maxWidth / 360;
            final y = box.maxHeight / 800;
            const badge = Size(132, 160);
            const middle = LockJacketPainter.badgeAt;
            return CustomPaint(
              painter: LockJacketPainter(
                paper: palette.lockPaper,
                jacket: palette.jacket,
                lapel: palette.lapel,
              ),
              child: Stack(
                children: [
                  Positioned(
                    left: Space.xl,
                    right: Space.xl,
                    top: 132 * y,
                    child: Semantics(
                      header: true,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Column(
                          children: [
                            Text(
                              'PaperWarden',
                              textScaler: TextScaler.noScaling,
                              style:
                                  text.displaySmall?.copyWith(color: Cloth.ink),
                            ),
                            Text(
                              'Locked',
                              style: text.bodyLarge?.copyWith(color: Cloth.ink),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    left: middle.dx * x - badge.width / 2,
                    top: middle.dy * y - badge.height / 2,
                    width: badge.width,
                    height: badge.height,
                    child: Semantics(
                      button: true,
                      label: 'Unlock with fingerprint or face',
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: _lock.unlockWithBiometric,
                        child: const Icon(
                          Icons.fingerprint,
                          size: 64,
                          color: Cloth.ink,
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    left: Space.xl,
                    right: Space.xl,
                    top: 660 * y,
                    // Both must fit under the badge.
                    child: MediaQuery.withClampedTextScaling(
                      maxScaleFactor: 1.5,
                      child: Column(
                        children: [
                          ExcludeSemantics(
                            child: Text(
                              'Touch the badge to unlock',
                              textAlign: TextAlign.center,
                              style: text.titleMedium?.copyWith(
                                color: Colors.white,
                              ),
                            ),
                          ),
                          const SizedBox(height: Space.lg),
                          LinkButton(
                            'Use PIN',
                            color: Colors.white,
                            alignment: Alignment.center,
                            onPressed: () => setState(() => _pin = true),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}
