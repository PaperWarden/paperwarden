import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperwarden/app.dart';
import 'package:paperwarden/lock/app_lock.dart';
import 'package:paperwarden/lock/lock_gate.dart';
import 'package:paperwarden/lock/pin_pad.dart';
import 'package:paperwarden/screens/settings_screen.dart';
import 'package:paperwarden/widgets/jacket.dart';

import 'jacket_helpers.dart';

class _FakeLock implements LockBackend {
  _FakeLock({this.pin, this.biometric = false});

  String? pin;
  bool biometric;
  bool recognized = true;
  bool secure = false;
  int waiting = 0;
  int asked = 0;

  @override
  LockPrefs prefs() => LockPrefs(enabled: pin != null, biometric: biometric);

  @override
  int wait() => waiting;

  @override
  Future<PinResult> check(String entered) async => PinResult(
        correct: pin == null || entered == pin,
        waitSeconds: entered == pin ? 0 : waiting,
      );

  @override
  Future<PinResult> setPin(String current, String next) async {
    final result = await check(current);
    if (result.correct) pin = next;
    return result;
  }

  @override
  Future<PinResult> remove(String current) async {
    final result = await check(current);
    if (result.correct) pin = null;
    return result;
  }

  @override
  Future<void> setBiometric(bool allowed) async => biometric = allowed;

  @override
  Future<bool> biometricAvailable() async => true;

  @override
  Future<bool> authenticate() async {
    asked++;
    return recognized;
  }

  @override
  Future<void> setSecure(bool on) async => secure = on;
}

Future<ProviderContainer> _start(WidgetTester tester, _FakeLock lock) async {
  tester.view.physicalSize = const Size(1080, 2400);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(
    overrides: [lockBackendProvider.overrideWithValue(lock)],
    child: const PaperWardenApp(),
  ));
  await tester.pumpAndSettle();
  return ProviderScope.containerOf(tester.element(find.byType(LockGate)));
}

Future<void> _enter(WidgetTester tester, String pin) async {
  for (final digit in pin.split('')) {
    await tester.tap(find.descendant(
      of: find.byType(PinPad),
      matching: find.text(digit),
    ));
    await tester.pump();
  }
  await tester.tap(find.text('OK'));
  await tester.pumpAndSettle();
}

Finder _row(String title) => find.descendant(
      of: find.byType(SettingsScreen),
      matching: find.text(title),
    );

void main() {
  testWidgets('without a PIN the app opens', (tester) async {
    final lock = _FakeLock();
    await _start(tester, lock);
    expect(find.byType(LockScreen), findsNothing);
    expect(lock.secure, isFalse);
  });

  testWidgets('with a PIN the app starts locked and only the PIN opens it',
      (tester) async {
    final lock = _FakeLock(pin: '2468');
    await _start(tester, lock);
    expect(find.text('PaperWarden is locked'), findsOneWidget);
    // What is behind is neither drawn nor read out.
    expect(find.byType(JacketTabs), findsNothing);
    expect(lock.secure, isTrue);

    await _enter(tester, '1111');
    expect(find.text('Wrong PIN. Try again.'), findsOneWidget);
    expect(find.byType(JacketTabs), findsNothing);

    await _enter(tester, '2468');
    expect(find.byType(LockScreen), findsNothing);
    expect(find.byType(JacketTabs), findsOneWidget);
  });

  for (final (platform, resets, screenshots) in [
    (TargetPlatform.android, "Clear PaperWarden's storage", true),
    (TargetPlatform.iOS, 'Delete PaperWarden and install it again', false),
  ]) {
    testWidgets('the words match what ${platform.name} can do', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      try {
        await _start(tester, _FakeLock(pin: '2468'));
        // It is said once it is needed.
        expect(find.textContaining(resets), findsNothing);
        await _enter(tester, '1111');
        expect(find.textContaining(resets), findsOneWidget);
        await _enter(tester, '2468');
        await openSettings(tester);
        expect(find.textContaining('keep it out of screenshots'),
            screenshots ? findsOneWidget : findsNothing);
        expect(find.textContaining('Ask for a PIN to open the app'),
            findsOneWidget);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  testWidgets('too many wrong PINs close the keypad for a while',
      (tester) async {
    final lock = _FakeLock(pin: '2468')..waiting = 2;
    await _start(tester, lock);
    expect(find.text('Try again in 2 seconds.'), findsOneWidget);
    await tester.tap(find.text('1'));
    await tester.pump();
    expect(find.bySemanticsLabel('0 digits entered'), findsOneWidget);

    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Try again in 1 second.'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    lock.waiting = 0;
    await _enter(tester, '2468');
    expect(find.byType(LockScreen), findsNothing);
  });

  testWidgets('it locks after a while in the background, keeping the screen',
      (tester) async {
    final container = await _start(tester, _FakeLock(pin: '2468'));
    await _enter(tester, '2468');
    await openSettings(tester);

    final notifier = container.read(appLockProvider.notifier);
    var now = DateTime(2026);
    notifier.clock = () => now;
    void leaveFor(Duration time) {
      final binding = tester.binding;
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        binding.handleAppLifecycleStateChanged(state);
      }
      now = now.add(time);
      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        binding.handleAppLifecycleStateChanged(state);
      }
    }

    // Long enough for the file picker.
    leaveFor(const Duration(seconds: 59));
    await tester.pumpAndSettle();
    expect(find.byType(LockScreen), findsNothing);

    leaveFor(const Duration(minutes: 1));
    await tester.pumpAndSettle();
    expect(find.byType(LockScreen), findsOneWidget);
    await _enter(tester, '2468');
    expect(find.byType(SettingsScreen), findsOneWidget);

    // A clock set back tells nothing, so it locks.
    leaveFor(const Duration(days: -1));
    await tester.pumpAndSettle();
    expect(find.byType(LockScreen), findsOneWidget);
  });

  testWidgets('Back leaves the locked app', (tester) async {
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      calls.add(call.method);
      return null;
    });
    await _start(tester, _FakeLock(pin: '2468'));
    calls.clear();
    await tester.binding.handlePopRoute();
    expect(calls, contains('SystemNavigator.pop'));
    expect(find.byType(LockScreen), findsOneWidget);
  });

  testWidgets('a fingerprint opens it, and failing leaves the PIN',
      (tester) async {
    final lock = _FakeLock(pin: '2468', biometric: true)..recognized = false;
    await _start(tester, lock);
    expect(lock.asked, 1);
    expect(find.byType(LockScreen), findsOneWidget);
    lock.recognized = true;
    // The PIN is there, and the badge still is after it.
    await tester.tap(find.text('Use PIN'));
    await tester.pumpAndSettle();
    expect(find.byType(PinPad), findsOneWidget);
    await tester.tap(find.text('Use fingerprint or face'));
    await tester.pumpAndSettle();
    expect(find.byType(LockScreen), findsNothing);
  });

  testWidgets('Settings sets, changes and removes the PIN', (tester) async {
    final lock = _FakeLock();
    await _start(tester, lock);
    await openSettings(tester);
    expect(_row('PIN'), findsNothing);

    await tester.tap(_row('App Lock'));
    await tester.pumpAndSettle();
    await _enter(tester, '2468');
    expect(find.text('Enter it again'), findsOneWidget);
    await _enter(tester, '2469');
    expect(find.textContaining("Those didn't match"), findsOneWidget);
    expect(lock.pin, isNull);
    await _enter(tester, '2468');
    await _enter(tester, '2468');
    expect(lock.pin, '2468');
    expect(lock.secure, isTrue);
    // Setting it does not lock the app under the user's hands.
    expect(find.byType(SettingsScreen), findsOneWidget);

    await tester.tap(_row('PIN'));
    await tester.pumpAndSettle();
    await _enter(tester, '0000');
    expect(find.text('Wrong PIN. Try again.'), findsOneWidget);
    await _enter(tester, '2468');
    await _enter(tester, '1357');
    await _enter(tester, '1357');
    expect(lock.pin, '1357');

    await tester.tap(_row('App Lock'));
    await tester.pumpAndSettle();
    await _enter(tester, '1357');
    expect(lock.pin, isNull);
    expect(lock.secure, isFalse);
    expect(_row('PIN'), findsNothing);
  });

  testWidgets('biometric unlock is turned on only by one that works',
      (tester) async {
    final lock = _FakeLock(pin: '2468')..recognized = false;
    await _start(tester, lock);
    await _enter(tester, '2468');
    await openSettings(tester);
    await tester.tap(_row('Biometric Unlock'));
    await tester.pumpAndSettle();
    expect(lock.biometric, isFalse);
    lock.recognized = true;
    await tester.tap(_row('Biometric Unlock'));
    await tester.pumpAndSettle();
    expect(lock.biometric, isTrue);
  });
}
