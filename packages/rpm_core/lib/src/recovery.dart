import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'blob.dart';
import 'hpke.dart';
import 'totp.dart' show base32Decode;

/// Optional recovery (ARCHITECTURE.md section 8). The phone holds only the
/// recovery PUBLIC key and adds `recovery_wrap = HPKE(pub, DEK)` to every new
/// blob, no prompt needed. The private key lives offline; host blobs plus the
/// private key decrypt everything, so this is strictly opt-in.

/// HPKE info string for recovery wraps.
final recoveryInfo = utf8.encode('RPM1 recovery');

Future<Uint8List> recoveryWrapDek(
  Uint8List recoveryPub,
  Uint8List entryId,
  Uint8List dek,
) => hpkeSeal(recoveryPub, recoveryInfo, BlobHeader.wrapAad(entryId), dek);

class RecoveryException implements Exception {
  final String message;
  RecoveryException(this.message);
  @override
  String toString() => 'RecoveryException: $message';
}

/// Decrypts a blob with the recovery private key, no phone involved.
Future<Uint8List> recoverBlob(Uint8List blob, HpkeKeyPair key) async {
  final (h, _) = parseBlobHeader(blob);
  final wrap = h.recoveryWrap;
  if (wrap == null) throw RecoveryException('blob has no recovery wrap');
  final Uint8List dek;
  try {
    dek = await hpkeOpen(
      key,
      recoveryInfo,
      BlobHeader.wrapAad(h.entryId),
      wrap,
    );
  } on HpkeException {
    throw RecoveryException('wrong recovery key or tampered blob');
  }
  try {
    return await openBlob(blob, dek);
  } finally {
    wipe(dek);
  }
}

const _alpha = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';

String base32Encode(List<int> data) {
  final b = StringBuffer();
  var buf = 0, bits = 0;
  for (final x in data) {
    buf = (buf << 8) | x;
    bits += 8;
    while (bits >= 5) {
      bits -= 5;
      b.write(_alpha[(buf >> bits) & 31]);
    }
    buf &= (1 << bits) - 1;
  }
  if (bits > 0) b.write(_alpha[(buf << (5 - bits)) & 31]);
  return b.toString();
}

Future<List<int>> _check(List<int> sk) async =>
    (await Sha256().hash([...utf8.encode('rpm-recovery-check'), ...sk])).bytes
        .sublist(0, 3);

/// 32-byte key + 3-byte checksum -> 56 base32 chars in groups of 4.
Future<String> encodeRecoveryKey(Uint8List sk) async {
  if (sk.length != 32) throw ArgumentError('recovery key must be 32 bytes');
  final s = base32Encode([...sk, ...await _check(sk)]);
  final groups = [for (var i = 0; i < s.length; i += 4) s.substring(i, i + 4)];
  return groups.join('-');
}

/// Inverse of [encodeRecoveryKey]. Ignores case, spaces and dashes.
Future<Uint8List> decodeRecoveryKey(String text) async {
  final clean = text.toUpperCase().replaceAll(RegExp(r'[\s-]'), '');
  final Uint8List raw;
  try {
    raw = base32Decode(clean);
  } on FormatException {
    throw RecoveryException('recovery key has invalid characters');
  }
  if (raw.length != 35) {
    throw RecoveryException('recovery key has the wrong length');
  }
  final sk = Uint8List.fromList(raw.sublist(0, 32));
  final want = await _check(sk);
  for (var i = 0; i < 3; i++) {
    if (raw[32 + i] != want[i]) {
      throw RecoveryException('recovery key checksum mismatch (typo?)');
    }
  }
  return sk;
}

/// Short human fingerprint of the recovery public key, shown on phone and
/// host so the user can tell which key a blob was wrapped to.
Future<String> recoveryFingerprint(Uint8List pub) async {
  final h = (await Sha256().hash(pub)).bytes;
  final s = base32Encode(h.sublist(0, 5));
  return '${s.substring(0, 4)}-${s.substring(4, 8)}';
}
