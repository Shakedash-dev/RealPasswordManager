import 'dart:async';

import 'package:flutter/services.dart';

/// Copies a secret and clears it after [clearAfter], but only if the
/// clipboard still holds it (the user may have copied something else).
/// Clipboard managers can keep their own history; that is outside our reach.
class SecretClipboard {
  final Duration clearAfter;
  SecretClipboard({this.clearAfter = const Duration(seconds: 20)});

  Timer? _timer;
  String? _value;
  DateTime? _until;

  /// Seconds left before it clears, or null if nothing is pending.
  int? get secondsLeft {
    if (_until == null) return null;
    final s = _until!.difference(DateTime.now()).inMilliseconds / 1000;
    return s <= 0 ? null : s.ceil();
  }

  Future<void> copy(String secret, {Duration? clearAfter}) async {
    await Clipboard.setData(ClipboardData(text: secret));
    final d = clearAfter ?? this.clearAfter;
    _timer?.cancel();
    _value = secret;
    _until = DateTime.now().add(d);
    _timer = Timer(d, clear);
  }

  Future<void> clear() async {
    _timer?.cancel();
    _timer = null;
    _until = null;
    final mine = _value;
    _value = null;
    if (mine == null) return;
    final now = await Clipboard.getData(Clipboard.kTextPlain);
    if (now?.text == mine) {
      await Clipboard.setData(const ClipboardData(text: ''));
    }
  }

  void dispose() => _timer?.cancel();
}
