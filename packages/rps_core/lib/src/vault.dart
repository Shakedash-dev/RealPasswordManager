import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'blob.dart';
import 'protocol.dart';

enum PromptAction {
  create,
  reveal,
  showOnPhone,
  totp,
  delete,
  pair,

  /// Add an older entry to the recovery phrase (one-time, per entry).
  addRecovery,

  /// Re-key an entry onto this phone from the recovery phrase. The label
  /// comes from the computer (this phone has no record of it yet).
  restore,
}

/// Everything the phone shows when asking the user. Built by the keeper from
/// its OWN registry and trusted-host list. Only [hostNote] is host-supplied
/// and must be rendered as untrusted text.
class Prompt {
  final PromptAction action;
  final String label; // from keeper registry (or create request, see below)
  final SecretType? type;
  final String hostName; // from pairing record, not from the request
  final String? hostNote; // untrusted free text from the host

  /// 2-digit code derived from the Noise channel binding and request id,
  /// computed independently by host and phone (see [requestMatchCode]).
  final String? matchCode;
  const Prompt({
    required this.action,
    required this.label,
    required this.hostName,
    this.type,
    this.hostNote,
    this.matchCode,
  });

  String get title => switch (action) {
    PromptAction.create => 'Save "$label"',
    PromptAction.reveal => 'Unlock "$label" on $hostName',
    PromptAction.showOnPhone => 'Show "$label" on this phone',
    PromptAction.totp => 'Code for "$label" to $hostName',
    PromptAction.delete => 'Delete "$label"',
    PromptAction.pair => 'Pair with "$label"',
    PromptAction.addRecovery => 'Add "$label" to the recovery phrase',
    PromptAction.restore => 'Restore "$label" to this phone',
  };

  String get subtitle {
    final b = StringBuffer('Requested by $hostName');
    if (matchCode != null) b.write(' - code $matchCode');
    if (hostNote != null && hostNote!.isNotEmpty) {
      b.write(' - host says: "$hostNote"');
    }
    return b.toString();
  }

  @override
  String toString() => '$title | $subtitle';
}

/// User declined, or biometric failed / was cancelled.
class VaultDenied implements Exception {
  final String message;
  VaultDenied([this.message = 'denied']);
  @override
  String toString() => 'VaultDenied: $message';
}

/// Key operation failed after approval (wrong key, wrong AAD, corrupt data).
class VaultUnwrapFailed implements Exception {
  @override
  String toString() => 'VaultUnwrapFailed';
}

/// Per-entry hardware keys. Android: AndroidKeystoreVault (AES-256-GCM,
/// auth-bound, per-use). Every seal/open of an auth-bound key shows a
/// biometric prompt built from [Prompt]; implementations throw [VaultDenied]
/// if the user declines.
abstract interface class KeyVault {
  Future<void> createKey(String alias, AuthLevel auth);
  Future<bool> containsKey(String alias);
  Future<void> deleteKey(String alias);

  /// Returns `iv(12) | ciphertext | tag(16)`.
  Future<Uint8List> seal(
    String alias,
    Uint8List plaintext,
    Uint8List aad,
    Prompt prompt,
  );
  Future<Uint8List> open(
    String alias,
    Uint8List sealed,
    Uint8List aad,
    Prompt prompt,
  );
}

/// In-memory vault for tests and desktop dev. NOT a security boundary:
/// keys are plain bytes in the Dart heap.
class SoftwareVault implements KeyVault {
  final Future<bool> Function(Prompt) approve;
  final _keys = <String, Uint8List>{};
  final prompts = <Prompt>[];
  final _gcm = AesGcm.with256bits();

  /// Return read-only byte arrays, as Flutter's platform channel does on
  /// Android (callers must not write to what a vault returns).
  final bool readOnlyResults;

  SoftwareVault({
    Future<bool> Function(Prompt)? approve,
    this.readOnlyResults = false,
  }) : approve = approve ?? ((_) async => true);

  Uint8List _out(Uint8List b) => readOnlyResults ? b.asUnmodifiableView() : b;

  @override
  Future<void> createKey(String alias, AuthLevel auth) async {
    if (_keys.containsKey(alias)) throw StateError('alias exists');
    _keys[alias] = Uint8List.fromList(SecretKeyData.random(length: 32).bytes);
  }

  @override
  Future<bool> containsKey(String alias) async => _keys.containsKey(alias);

  @override
  Future<void> deleteKey(String alias) async {
    _keys.remove(alias)?.fillRange(0, 32, 0);
  }

  Future<SecretKey> _auth(String alias, Prompt p) async {
    final k = _keys[alias];
    if (k == null) throw StateError('no key $alias');
    prompts.add(p);
    if (!await approve(p)) throw VaultDenied();
    return SecretKey(k);
  }

  @override
  Future<Uint8List> seal(
    String alias,
    Uint8List plaintext,
    Uint8List aad,
    Prompt prompt,
  ) async {
    final key = await _auth(alias, prompt);
    final box = await _gcm.encrypt(
      plaintext,
      secretKey: key,
      nonce: _gcm.newNonce(),
      aad: aad,
    );
    return _out(
      Uint8List.fromList([...box.nonce, ...box.cipherText, ...box.mac.bytes]),
    );
  }

  @override
  Future<Uint8List> open(
    String alias,
    Uint8List sealed,
    Uint8List aad,
    Prompt prompt,
  ) async {
    final key = await _auth(alias, prompt);
    if (sealed.length < 28) throw VaultUnwrapFailed();
    try {
      return _out(
        Uint8List.fromList(
          await _gcm.decrypt(
            SecretBox(
              sealed.sublist(12, sealed.length - 16),
              nonce: sealed.sublist(0, 12),
              mac: Mac(sealed.sublist(sealed.length - 16)),
            ),
            secretKey: key,
            aad: aad,
          ),
        ),
      );
    } on SecretBoxAuthenticationError {
      throw VaultUnwrapFailed();
    }
  }
}
