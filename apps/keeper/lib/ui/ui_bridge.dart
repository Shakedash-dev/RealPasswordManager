import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:rpm_core/rpm_core.dart';

import '../platform/platform.dart';
import 'approval_screen.dart';
import 'secret_screen.dart';

/// [KeeperUi] backed by Flutter screens on a navigator.
class AppKeeperUi implements KeeperUi {
  final GlobalKey<NavigatorState> navigator;
  final KeeperPlatform platform;
  final Duration timeout;
  AppKeeperUi(
    this.navigator,
    this.platform, {
    this.timeout = const Duration(seconds: 60),
  });

  Future<T?> _push<T>(Prompt p, Widget Function() screen) async {
    if (!await platform.bringToFront(p, timeout: timeout)) return null;
    final nav = navigator.currentState;
    if (nav == null) return null;
    return nav.push<T>(
      MaterialPageRoute(builder: (_) => screen(), fullscreenDialog: true),
    );
  }

  /// Approval screen, then a user-presence check (biometric / device
  /// credential) so a bystander tapping "Approve" is not enough.
  @override
  Future<bool> confirm(Prompt p) async {
    final ok = await _push<bool>(
      p,
      () => ApprovalScreen(prompt: p, timeout: timeout),
    );
    if (ok != true) return false;
    return platform.authenticate(p);
  }

  /// Code entry first; the fingerprint (Keystore op or [confirm]) follows.
  @override
  Future<String?> enterCode(Prompt p, {required int attempt}) => _push<String>(
    p,
    () => CodeEntryScreen(prompt: p, attempt: attempt, timeout: timeout),
  );

  @override
  Future<void> showSecret(Prompt p, Uint8List plaintext) async {
    // Copy: the keeper zeroes its buffer after we return.
    final text = utf8.decode(plaintext, allowMalformed: true);
    await platform.setSecureWindow(true);
    try {
      await _push<void>(p, () => SecretScreen(prompt: p, secret: text));
    } finally {
      await platform.setSecureWindow(false);
    }
  }
}
