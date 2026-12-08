import 'dart:math';
import 'dart:typed_data';

import 'blob.dart';
import 'client.dart';
import 'protocol.dart';
import 'recovery.dart';
import 'totp.dart';

final _rng = Random.secure();

/// Host side of storing and reading secrets (ARCHITECTURE.md section 6).
///
/// The secret is encrypted and decrypted HERE, on the computer that typed it
/// and uses it. The phone never sees it: it only wraps a fresh 32-byte DEK
/// with the entry's Keystore key (`wrap`) and, after the user approves,
/// unwraps it again (`unwrap`). TOTP seeds and phone_only entries are the
/// exceptions: the phone decrypts those itself (`totp`, `reveal`) and only a
/// code, or nothing, comes back.
extension HostCrypto on RpmClient {
  /// Stores a new secret. [args]: `type`, `label`, optional `release`
  /// (`phone_only`) and `reason`. Returns the phone's answer (`entry_id`,
  /// `type`, `release`, `recovery`) with the finished blob as body.
  Future<RpmMessage> createEntry(
    Map<String, dynamic> args, {
    required Uint8List body,
    void Function(String code)? onMatchCode,
  }) async {
    final type = typeFromWire(args['type']);
    if (type == SecretType.totp) {
      try {
        TotpParams.parseBytes(body);
      } on FormatException catch (e) {
        throw RpmError(ErrorCode.badRequest, 'bad TOTP secret: ${e.message}');
      }
    }
    final dek = Uint8List.fromList(List.generate(32, (_) => _rng.nextInt(256)));
    try {
      final r = await request(
        Op.wrap,
        args,
        body: Uint8List.fromList(dek),
        onMatchCode: onMatchCode,
      );
      final entryId = hexDecode(r.json['entry_id'] as String);
      final rpHex = r.json['recovery_pub'];
      final rp = rpHex is String ? hexDecode(rpHex) : null;
      final blob = await sealBlob(
        entryId: entryId,
        type: type,
        wrappedDek: r.body,
        dek: dek,
        plaintext: body,
        recoveryWrap: rp == null
            ? null
            : await recoveryWrapDek(
                rp,
                entryId,
                typeFromWire(r.json['type']),
                releaseFromWire(r.json['release']),
                dek,
              ),
      );
      return RpmMessage({
        for (final e in r.json.entries)
          if (e.key != 'recovery_pub') e.key: e.value,
        'recovery': rp != null,
      }, blob);
    } finally {
      wipe(dek);
    }
  }

  /// Reads a secret. Default: the phone returns the DEK after approval and
  /// the blob is decrypted here; the body of the answer is the plaintext.
  /// `mode: 'phone'` (or a phone_only entry): the phone decrypts and shows
  /// it, and the answer has `shown_on_phone: true` and no body.
  Future<RpmMessage> revealEntry(
    Map<String, dynamic> args, {
    required Uint8List body,
    void Function(String code)? onMatchCode,
  }) async {
    final a = {...args}..remove('mode');
    if (args['mode'] == 'phone') {
      return request(Op.reveal, a, body: body, onMatchCode: onMatchCode);
    }
    final int headerLen;
    try {
      (_, headerLen) = parseBlobHeader(body);
    } on BlobFormatException catch (e) {
      throw RpmError(ErrorCode.badRequest, 'bad blob: ${e.message}');
    }
    final RpmMessage r;
    try {
      r = await request(
        Op.unwrap,
        a,
        // Only the header: the phone needs the wrapped DEK, not the data.
        body: Uint8List.sublistView(body, 0, headerLen),
        onMatchCode: onMatchCode,
      );
    } on RpmError catch (e) {
      if (e.code == ErrorCode.policy && e.message == 'phone_only') {
        return request(Op.reveal, a, body: body, onMatchCode: onMatchCode);
      }
      rethrow;
    }
    final dek = r.body;
    try {
      final pt = await openBlob(body, dek);
      return RpmMessage({...r.json, 'shown_on_phone': false}, pt);
    } on BlobFormatException {
      throw RpmError(ErrorCode.mismatch, 'blob corrupt or tampered');
    } finally {
      wipe(dek);
    }
  }
}
