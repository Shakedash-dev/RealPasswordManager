import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// HPKE (RFC 9180), base mode, single-shot, one suite only:
/// DHKEM(X25519, HKDF-SHA256) / HKDF-SHA256 / ChaCha20-Poly1305.
/// Used for the optional recovery wrap of each entry's DEK.

class HpkeException implements Exception {
  final String message;
  HpkeException(this.message);
  @override
  String toString() => 'HpkeException: $message';
}

final _kemSuite = [...ascii.encode('KEM'), 0x00, 0x20];
final _hpkeSuite = [
  ...ascii.encode('HPKE'),
  0x00,
  0x20,
  0x00,
  0x01,
  0x00,
  0x03,
];
final _v1 = ascii.encode('HPKE-v1');
final _hmac = Hmac.sha256();
final _aead = Chacha20.poly1305Aead();
final _x = X25519();

Future<Uint8List> _extract(List<int> salt, List<int> ikm) async {
  final s = salt.isEmpty ? Uint8List(32) : salt;
  return Uint8List.fromList(
    (await _hmac.calculateMac(ikm, secretKey: SecretKey(s))).bytes,
  );
}

Future<Uint8List> _expand(Uint8List prk, List<int> info, int len) async {
  final out = BytesBuilder();
  var t = <int>[];
  for (var i = 1; out.length < len; i++) {
    t = (await _hmac.calculateMac([
      ...t,
      ...info,
      i,
    ], secretKey: SecretKey(prk))).bytes;
    out.add(t);
  }
  return Uint8List.sublistView(out.toBytes(), 0, len);
}

Future<Uint8List> _labeledExtract(
  List<int> suite,
  List<int> salt,
  String label,
  List<int> ikm,
) => _extract(salt, [..._v1, ...suite, ...ascii.encode(label), ...ikm]);

Future<Uint8List> _labeledExpand(
  List<int> suite,
  Uint8List prk,
  String label,
  List<int> info,
  int len,
) => _expand(prk, [
  len >> 8,
  len & 0xff,
  ..._v1,
  ...suite,
  ...ascii.encode(label),
  ...info,
], len);

Future<Uint8List> _pub(Uint8List sk) async => Uint8List.fromList(
  (await (await _x.newKeyPairFromSeed(sk)).extractPublicKey()).bytes,
);

Future<Uint8List> _dh(Uint8List sk, Uint8List pk) async {
  final kp = await _x.newKeyPairFromSeed(sk);
  final s = await _x.sharedSecretKey(
    keyPair: kp,
    remotePublicKey: SimplePublicKey(pk, type: KeyPairType.x25519),
  );
  final b = Uint8List.fromList(await s.extractBytes());
  if (b.every((x) => x == 0)) throw HpkeException('degenerate DH');
  return b;
}

class HpkeKeyPair {
  final Uint8List sk;
  final Uint8List pk;
  HpkeKeyPair(this.sk, this.pk);

  static Future<HpkeKeyPair> generate() async {
    final sk = Uint8List.fromList(SecretKeyData.random(length: 32).bytes);
    return HpkeKeyPair(sk, await _pub(sk));
  }

  static Future<HpkeKeyPair> fromPrivate(Uint8List sk) async {
    if (sk.length != 32) throw HpkeException('bad private key length');
    return HpkeKeyPair(Uint8List.fromList(sk), await _pub(sk));
  }

  /// RFC 9180 DeriveKeyPair for X25519.
  static Future<HpkeKeyPair> derive(List<int> ikm) async {
    final prk = await _labeledExtract(_kemSuite, const [], 'dkp_prk', ikm);
    final sk = await _labeledExpand(_kemSuite, prk, 'sk', const [], 32);
    return HpkeKeyPair(sk, await _pub(sk));
  }
}

Future<Uint8List> _sharedSecret(
  Uint8List dh,
  Uint8List enc,
  Uint8List pkR,
) async {
  final prk = await _labeledExtract(_kemSuite, const [], 'eae_prk', dh);
  return _labeledExpand(_kemSuite, prk, 'shared_secret', [...enc, ...pkR], 32);
}

/// (key, base_nonce) from the base-mode key schedule.
Future<(Uint8List, Uint8List)> _keySchedule(
  Uint8List ss,
  List<int> info,
) async {
  final pskIdHash = await _labeledExtract(
    _hpkeSuite,
    const [],
    'psk_id_hash',
    const [],
  );
  final infoHash = await _labeledExtract(
    _hpkeSuite,
    const [],
    'info_hash',
    info,
  );
  final ctx = [0x00, ...pskIdHash, ...infoHash];
  final secret = await _labeledExtract(_hpkeSuite, ss, 'secret', const []);
  return (
    await _labeledExpand(_hpkeSuite, secret, 'key', ctx, 32),
    await _labeledExpand(_hpkeSuite, secret, 'base_nonce', ctx, 12),
  );
}

/// Exposed for KATs only.
Future<
  ({Uint8List enc, Uint8List sharedSecret, Uint8List key, Uint8List nonce})
>
hpkeSetupSenderForTest(Uint8List pkR, List<int> info, HpkeKeyPair eph) async {
  final ss = await _sharedSecret(await _dh(eph.sk, pkR), eph.pk, pkR);
  final (k, n) = await _keySchedule(ss, info);
  return (enc: eph.pk, sharedSecret: ss, key: k, nonce: n);
}

/// Single-shot seal. Returns `enc(32) | ciphertext | tag(16)`.
Future<Uint8List> hpkeSeal(
  Uint8List pkR,
  List<int> info,
  List<int> aad,
  List<int> pt, {
  HpkeKeyPair? ephemeral,
}) async {
  if (pkR.length != 32) throw HpkeException('bad public key length');
  final eph = ephemeral ?? await HpkeKeyPair.generate();
  final ss = await _sharedSecret(await _dh(eph.sk, pkR), eph.pk, pkR);
  final (key, nonce) = await _keySchedule(ss, info);
  final box = await _aead.encrypt(
    pt,
    secretKey: SecretKey(key),
    nonce: nonce,
    aad: aad,
  );
  return Uint8List.fromList([...eph.pk, ...box.cipherText, ...box.mac.bytes]);
}

/// Single-shot open of [hpkeSeal] output.
Future<Uint8List> hpkeOpen(
  HpkeKeyPair r,
  List<int> info,
  List<int> aad,
  Uint8List sealed,
) async {
  if (sealed.length < 32 + 16) throw HpkeException('short ciphertext');
  final enc = Uint8List.sublistView(sealed, 0, 32);
  final ss = await _sharedSecret(await _dh(r.sk, enc), enc, r.pk);
  final (key, nonce) = await _keySchedule(ss, info);
  try {
    return Uint8List.fromList(
      await _aead.decrypt(
        SecretBox(
          sealed.sublist(32, sealed.length - 16),
          nonce: nonce,
          mac: Mac(sealed.sublist(sealed.length - 16)),
        ),
        secretKey: SecretKey(key),
        aad: aad,
      ),
    );
  } on SecretBoxAuthenticationError {
    throw HpkeException('decryption failed');
  }
}
