// App Lock: whether the app is locked, and what may unlock it.
//
// The Rust store keeps the PIN (as a salted hash) and limits guessing. This
// layer decides when the app locks: at every start, and when it comes back
// after more than [lockAfter] in the background. The lock keeps other people
// out of the app on an unlocked phone; it does not encrypt anything.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../src/rust/api/settings.dart';

export '../src/rust/api/settings.dart' show LockPrefs, PinResult;

/// The channel to `AppLock.kt`.
const lockChannel = MethodChannel('dev.paperwarden/lock');

/// How long the app may be in the background without locking: enough for
/// the system's file picker or camera.
const lockAfter = Duration(minutes: 1);

const minPinDigits = 4;
const maxPinDigits = 12;

/// Where the lock is kept, and the platform's biometric prompt.
abstract interface class LockBackend {
  LockPrefs prefs();

  /// Seconds until a PIN may be tried.
  int wait();
  Future<PinResult> check(String pin);
  Future<PinResult> setPin(String current, String pin);
  Future<PinResult> remove(String current);
  Future<void> setBiometric(bool allowed);

  Future<bool> biometricAvailable();

  /// Shows the system's prompt; true only if it recognized the user.
  Future<bool> authenticate();

  /// Keeps the app's content out of screenshots and the recents view.
  Future<void> setSecure(bool secure);
}

/// The Rust store and `AppLock.kt`.
class StoreLockBackend implements LockBackend {
  StoreLockBackend(this._store);

  final SettingsStore _store;

  @override
  LockPrefs prefs() => _store.lockPrefs();

  @override
  int wait() => _store.pinWait();

  @override
  Future<PinResult> check(String pin) => _store.checkPin(pin: pin);

  @override
  Future<PinResult> setPin(String current, String pin) =>
      _store.setPin(current: current, new_: pin);

  @override
  Future<PinResult> remove(String current) =>
      _store.removePin(current: current);

  @override
  Future<void> setBiometric(bool allowed) =>
      _store.setLockBiometric(allowed: allowed);

  Future<bool> _ask(String method) async {
    try {
      return await lockChannel.invokeMethod<bool>(method) ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<bool> biometricAvailable() => _ask('biometricAvailable');

  @override
  Future<bool> authenticate() => _ask('authenticate');

  @override
  Future<void> setSecure(bool secure) async {
    try {
      await lockChannel.invokeMethod<void>('setSecure', {'secure': secure});
    } on MissingPluginException {
      // No such protection on this platform yet.
    }
  }
}

/// The lock's store. `main` overrides it with the local database; null means
/// there is none, and App Lock cannot be turned on.
final lockBackendProvider = Provider<LockBackend?>((ref) => null);

@immutable
class AppLockState {
  const AppLockState({
    this.available = false,
    this.enabled = false,
    this.biometric = false,
    this.locked = false,
  });

  /// Whether there is a store to keep a PIN in.
  final bool available;
  final bool enabled;
  final bool biometric;
  final bool locked;

  AppLockState copyWith({bool? locked}) => AppLockState(
        available: available,
        enabled: enabled,
        biometric: biometric,
        locked: locked ?? this.locked,
      );
}

final appLockProvider =
    NotifierProvider<AppLockNotifier, AppLockState>(AppLockNotifier.new);

/// Whether this device has a fingerprint or face enrolled.
final biometricAvailableProvider = FutureProvider.autoDispose<bool>(
  (ref) async =>
      await ref.watch(lockBackendProvider)?.biometricAvailable() ?? false,
);

class AppLockNotifier extends Notifier<AppLockState> {
  LockBackend? get _backend => ref.read(lockBackendProvider);

  /// The clock; tests replace it.
  @visibleForTesting
  DateTime Function() clock = DateTime.now;
  DateTime? _left;

  @override
  AppLockState build() {
    final state = _read(ref.watch(lockBackendProvider));
    return state.copyWith(locked: state.enabled);
  }

  AppLockState _read(LockBackend? backend) {
    if (backend == null) return const AppLockState();
    final prefs = backend.prefs();
    backend.setSecure(prefs.enabled).ignore();
    return AppLockState(
      available: true,
      enabled: prefs.enabled,
      biometric: prefs.biometric,
    );
  }

  /// The app went to the background.
  void left() => _left ??= clock();

  /// The app came back: lock it if it was away for long, or if the clock
  /// was changed and there is no telling.
  void returned() {
    final left = _left;
    _left = null;
    if (left == null || !state.enabled) return;
    final away = clock().difference(left);
    if (away >= lockAfter || away.isNegative) {
      state = state.copyWith(locked: true);
    }
  }

  int wait() => _backend?.wait() ?? 0;

  /// Unlocks if [pin] is right.
  Future<PinResult> unlock(String pin) async {
    final result = await _backend!.check(pin);
    if (result.correct) state = state.copyWith(locked: false);
    return result;
  }

  /// Unlocks with the system's prompt, if the user allowed that.
  Future<bool> unlockWithBiometric() async {
    if (!state.biometric || !await _backend!.authenticate()) return false;
    state = state.copyWith(locked: false);
    return true;
  }

  /// Checks the PIN without changing anything.
  Future<PinResult> check(String pin) => _backend!.check(pin);

  Future<PinResult> setPin(String current, String pin) =>
      _change(() => _backend!.setPin(current, pin));

  Future<PinResult> remove(String current) =>
      _change(() => _backend!.remove(current));

  Future<PinResult> _change(Future<PinResult> Function() change) async {
    final result = await change();
    if (result.correct) state = _read(_backend);
    return result;
  }

  /// Allowing biometrics asks for one first, so that it is known to work.
  Future<void> setBiometric(bool allowed) async {
    if (allowed && !await _backend!.authenticate()) return;
    await _backend!.setBiometric(allowed);
    state = _read(_backend);
  }
}
