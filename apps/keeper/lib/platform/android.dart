import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:rpm_core/rpm_core.dart';

import 'platform.dart';

const _keystore = MethodChannel('rpm/keystore');
const _system = MethodChannel('rpm/system');

Map<String, Object?> _promptArgs(Prompt p) => {
  'title': p.title,
  'subtitle': p.subtitle,
  'action': p.action.name,
};

/// Per-entry keys in Android Keystore (see KeystoreBridge.kt).
/// UNVERIFIED in CI: needs a real device for Keystore + BiometricPrompt.
class AndroidKeystoreVault implements KeyVault {
  /// Set while a native biometric prompt is up, so the app can show what is
  /// being approved behind it.
  final ValueNotifier<Prompt?> activePrompt = ValueNotifier(null);
  final KeeperPlatform platform;
  AndroidKeystoreVault(this.platform);

  Future<T> _call<T>(String method, Map<String, Object?> args) async {
    try {
      return (await _keystore.invokeMethod<T>(method, args)) as T;
    } on PlatformException catch (e) {
      switch (e.code) {
        case 'denied':
          throw VaultDenied(e.message ?? 'denied');
        case 'unwrap_failed':
          throw VaultUnwrapFailed();
        case 'invalidated':
          throw RpmError(
            ErrorCode.internal,
            'key invalidated by a biometric change; this entry cannot be decrypted',
          );
        default:
          throw RpmError(
            ErrorCode.internal,
            'keystore: ${e.code}${e.message == null ? '' : ' (${e.message})'}',
          );
      }
    }
  }

  @override
  Future<void> createKey(String alias, AuthLevel auth) =>
      _call<void>('createKey', {'alias': alias, 'auth': authToWire(auth)});

  @override
  Future<bool> containsKey(String alias) =>
      _call<bool>('containsKey', {'alias': alias});

  @override
  Future<void> deleteKey(String alias) =>
      _call<void>('deleteKey', {'alias': alias});

  Future<Uint8List> _crypt(
    String method,
    String alias,
    Uint8List data,
    Uint8List aad,
    Prompt prompt,
  ) async {
    if (!await platform.bringToFront(prompt)) throw VaultDenied('not opened');
    activePrompt.value = prompt;
    try {
      // The channel hands back a read-only view; return a buffer callers
      // own, so they can wipe it.
      return Uint8List.fromList(
        await _call<Uint8List>(method, {
          'alias': alias,
          'data': data,
          'aad': aad,
          ..._promptArgs(prompt),
        }),
      );
    } finally {
      activePrompt.value = null;
    }
  }

  @override
  Future<Uint8List> seal(
    String alias,
    Uint8List plaintext,
    Uint8List aad,
    Prompt prompt,
  ) => _crypt('seal', alias, plaintext, aad, prompt);

  @override
  Future<Uint8List> open(
    String alias,
    Uint8List sealed,
    Uint8List aad,
    Prompt prompt,
  ) => _crypt('open', alias, sealed, aad, prompt);
}

class AndroidKeeperPlatform implements KeeperPlatform {
  @override
  Future<String> filesDir() async =>
      (await _system.invokeMethod<String>('filesDir'))!;

  @override
  Future<Uint8List> wrapDeviceSecret(Uint8List plaintext) async =>
      (await _system.invokeMethod<Uint8List>('wrapDevice', {
        'data': plaintext,
      }))!;

  @override
  Future<Uint8List> unwrapDeviceSecret(Uint8List wrapped) async =>
      Uint8List.fromList(
        (await _system.invokeMethod<Uint8List>('unwrapDevice', {
          'data': wrapped,
        }))!,
      );

  @override
  Future<String> deviceName() async =>
      (await _system.invokeMethod<String>('deviceName')) ?? 'Android';

  @override
  Future<void> startForegroundService(String status) =>
      _system.invokeMethod('startService', {'status': status});

  @override
  Future<void> stopForegroundService() => _system.invokeMethod('stopService');

  @override
  Future<bool> bringToFront(
    Prompt p, {
    Duration timeout = const Duration(seconds: 60),
  }) async =>
      (await _system.invokeMethod<bool>('bringToFront', {
        ..._promptArgs(p),
        'timeoutMs': timeout.inMilliseconds,
      })) ??
      false;

  @override
  Future<bool> authenticate(Prompt p) async {
    try {
      return (await _system.invokeMethod<bool>(
            'authenticate',
            _promptArgs(p),
          )) ??
          false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<void> setSecureWindow(bool secure) =>
      _system.invokeMethod('setSecure', {'secure': secure});

  @override
  Future<bool> requestNotificationPermission() async =>
      (await _system.invokeMethod<bool>('requestNotificationPermission')) ??
      false;

  @override
  Future<bool> isIgnoringBatteryOptimizations() async =>
      (await _system.invokeMethod<bool>('isIgnoringBatteryOptimizations')) ??
      false;

  @override
  Future<void> requestIgnoreBatteryOptimizations() =>
      _system.invokeMethod('requestIgnoreBatteryOptimizations');

  @override
  Future<bool> canUseFullScreenIntent() async =>
      (await _system.invokeMethod<bool>('canUseFullScreenIntent')) ?? true;

  @override
  Future<void> requestFullScreenIntent() =>
      _system.invokeMethod('requestFullScreenIntent');

  @override
  Future<void> openStatusNotificationSettings() =>
      _system.invokeMethod('openStatusNotificationSettings');
}
