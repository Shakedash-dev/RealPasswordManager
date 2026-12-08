import 'dart:typed_data';

import 'package:rpm_core/rpm_core.dart';

/// Everything the keeper needs from the OS that is not the per-entry vault.
/// Android: [AndroidKeeperPlatform]. Tests: a fake.
abstract interface class KeeperPlatform {
  /// App-private directory for state.json and the wrapped device key.
  Future<String> filesDir();

  /// Wrap/unwrap with a non-auth-bound Keystore key. Used for the keeper's
  /// Noise static private key, which the background listener needs without
  /// a prompt. Protects at rest (file copy), not against code running as us.
  Future<Uint8List> wrapDeviceSecret(Uint8List plaintext);
  Future<Uint8List> unwrapDeviceSecret(Uint8List wrapped);

  Future<String> deviceName();

  /// Foreground service that keeps the process (and the listener) alive.
  Future<void> startForegroundService(String status);
  Future<void> stopForegroundService();

  /// Bring the activity to the front (full-screen intent / heads-up
  /// notification when in background). Returns false if the user did not
  /// open the app within [timeout].
  Future<bool> bringToFront(Prompt p, {Duration timeout});

  /// User-presence check without a key (pairing, delete).
  Future<bool> authenticate(Prompt p);

  /// FLAG_SECURE on the activity window (no screenshots / recents preview).
  Future<void> setSecureWindow(bool secure);

  Future<bool> requestNotificationPermission();
  Future<bool> isIgnoringBatteryOptimizations();
  Future<void> requestIgnoreBatteryOptimizations();

  /// Android 14+: may this app wake the screen with a full-screen request?
  Future<bool> canUseFullScreenIntent();
  Future<void> requestFullScreenIntent();
  Future<void> openStatusNotificationSettings();
}
