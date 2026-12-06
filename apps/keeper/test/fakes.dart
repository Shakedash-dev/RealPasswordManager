import 'dart:typed_data';

import 'package:rps_core/rps_core.dart';
import 'package:rps_keeper/platform/platform.dart';

/// Fake OS layer. "Wrapping" is XOR so tests can see it is not plaintext.
class FakePlatform implements KeeperPlatform {
  final String dir;
  bool authAnswer = true;
  bool frontAnswer = true;
  bool? secure;
  final secureLog = <bool>[];
  final authPrompts = <Prompt>[];
  String? serviceStatus;

  FakePlatform(this.dir);

  @override
  Future<String> filesDir() async => dir;
  @override
  Future<Uint8List> wrapDeviceSecret(Uint8List p) async =>
      Uint8List.fromList(p.map((b) => b ^ 0x5a).toList());
  @override
  Future<Uint8List> unwrapDeviceSecret(Uint8List w) async =>
      Uint8List.fromList(w.map((b) => b ^ 0x5a).toList());
  @override
  Future<String> deviceName() async => 'Test Pixel';
  @override
  Future<void> startForegroundService(String status) async =>
      serviceStatus = status;
  @override
  Future<void> stopForegroundService() async => serviceStatus = null;
  @override
  Future<bool> bringToFront(
    Prompt p, {
    Duration timeout = const Duration(seconds: 60),
  }) async => frontAnswer;
  @override
  Future<bool> authenticate(Prompt p) async {
    authPrompts.add(p);
    return authAnswer;
  }

  @override
  Future<void> setSecureWindow(bool s) async {
    secure = s;
    secureLog.add(s);
  }

  @override
  Future<bool> requestNotificationPermission() async => true;
  @override
  Future<bool> isIgnoringBatteryOptimizations() async => true;
  @override
  Future<void> requestIgnoreBatteryOptimizations() async {}
}
