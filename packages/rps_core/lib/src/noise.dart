import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// Minimal Noise implementation: only Noise_IK and Noise_IKpsk2 with
/// 25519 / ChaChaPoly / SHA256 (Noise rev 34). Interop-tested against the
/// Python `noiseprotocol` library.

class NoiseException implements Exception {
  final String message;
  NoiseException(this.message);
  @override
  String toString() => 'NoiseException: $message';
}

const noisePrologue = 'RPS/1';
const noiseMaxMessage = 65535;
const _dh = 32;
const _tag = 16;

class NoiseKeyPair {
  final Uint8List priv;
  final Uint8List pub;
  NoiseKeyPair(this.priv, this.pub);

  static Future<NoiseKeyPair> generate() async {
    final kp = await X25519().newKeyPair();
    final priv = Uint8List.fromList(await kp.extractPrivateKeyBytes());
    final pub = Uint8List.fromList((await kp.extractPublicKey()).bytes);
    return NoiseKeyPair(priv, pub);
  }

  static Future<NoiseKeyPair> fromPrivate(Uint8List priv) async {
    final kp = await X25519().newKeyPairFromSeed(priv);
    final pub = Uint8List.fromList((await kp.extractPublicKey()).bytes);
    return NoiseKeyPair(Uint8List.fromList(priv), pub);
  }
}

Future<Uint8List> _dhFn(NoiseKeyPair local, Uint8List remotePub) async {
  final kp = SimpleKeyPairData(
    local.priv,
    publicKey: SimplePublicKey(local.pub, type: KeyPairType.x25519),
    type: KeyPairType.x25519,
  );
  final s = await X25519().sharedSecretKey(
    keyPair: kp,
    remotePublicKey: SimplePublicKey(remotePub, type: KeyPairType.x25519),
  );
  final out = Uint8List.fromList(await s.extractBytes());
  if (out.every((b) => b == 0)) throw NoiseException('degenerate DH output');
  return out;
}

Future<Uint8List> _hmac(Uint8List key, List<int> data) async {
  final m = await Hmac.sha256().calculateMac(data, secretKey: SecretKey(key));
  return Uint8List.fromList(m.bytes);
}

Future<List<Uint8List>> _hkdf(Uint8List ck, Uint8List ikm, int n) async {
  final temp = await _hmac(ck, ikm);
  final o1 = await _hmac(temp, [1]);
  final o2 = await _hmac(temp, [...o1, 2]);
  if (n == 2) return [o1, o2];
  final o3 = await _hmac(temp, [...o2, 3]);
  return [o1, o2, o3];
}

Future<Uint8List> _sha256(List<int> d) async =>
    Uint8List.fromList((await Sha256().hash(d)).bytes);

final _chacha = Chacha20.poly1305Aead();

Uint8List _nonce(int n) {
  final b = Uint8List(12);
  ByteData.sublistView(b).setUint64(4, n, Endian.little);
  return b;
}

Future<Uint8List> _enc(Uint8List k, int n, List<int> ad, List<int> pt) async {
  final box = await _chacha.encrypt(
    pt,
    secretKey: SecretKey(k),
    nonce: _nonce(n),
    aad: ad,
  );
  return Uint8List.fromList([...box.cipherText, ...box.mac.bytes]);
}

Future<Uint8List> _dec(Uint8List k, int n, List<int> ad, Uint8List ct) async {
  if (ct.length < _tag) throw NoiseException('short ciphertext');
  try {
    final pt = await _chacha.decrypt(
      SecretBox(
        ct.sublist(0, ct.length - _tag),
        nonce: _nonce(n),
        mac: Mac(ct.sublist(ct.length - _tag)),
      ),
      secretKey: SecretKey(k),
      aad: ad,
    );
    return Uint8List.fromList(pt);
  } on SecretBoxAuthenticationError {
    throw NoiseException('decryption failed');
  }
}

class _Sym {
  Uint8List ck;
  Uint8List h;
  Uint8List? k;
  int n = 0;
  _Sym._(this.ck, this.h);

  static Future<_Sym> init(String name) async {
    final nb = name.codeUnits;
    final h = nb.length <= 32
        ? (Uint8List(32)..setRange(0, nb.length, nb))
        : await _sha256(nb);
    return _Sym._(h, Uint8List.fromList(h));
  }

  Future<void> mixHash(List<int> d) async => h = await _sha256([...h, ...d]);

  Future<void> mixKey(Uint8List ikm) async {
    final o = await _hkdf(ck, ikm, 2);
    ck = o[0];
    k = o[1];
    n = 0;
  }

  Future<void> mixKeyAndHash(Uint8List ikm) async {
    final o = await _hkdf(ck, ikm, 3);
    ck = o[0];
    await mixHash(o[1]);
    k = o[2];
    n = 0;
  }

  Future<Uint8List> encryptAndHash(Uint8List pt) async {
    final ct = k == null ? pt : await _enc(k!, n++, h, pt);
    await mixHash(ct);
    return ct;
  }

  Future<Uint8List> decryptAndHash(Uint8List ct) async {
    final pt = k == null ? ct : await _dec(k!, n, h, ct);
    if (k != null) n++;
    await mixHash(ct);
    return pt;
  }

  Future<List<Uint8List>> split() async => _hkdf(ck, Uint8List(0), 2);
}

/// Established transport. [encrypt]/[decrypt] must be called in order.
class NoiseSession {
  final Uint8List _sendKey;
  final Uint8List _recvKey;
  int _sendN = 0;
  int _recvN = 0;

  /// Handshake hash, identical on both sides. Usable as a channel binding.
  final Uint8List handshakeHash;

  /// Peer static public key, authenticated by the handshake.
  final Uint8List remoteStatic;

  NoiseSession._(
    this._sendKey,
    this._recvKey,
    this.handshakeHash,
    this.remoteStatic,
  );

  Future<Uint8List> encrypt(Uint8List pt) async {
    if (pt.length + _tag > noiseMaxMessage) {
      throw NoiseException('message too large');
    }
    return _enc(_sendKey, _sendN++, const [], pt);
  }

  Future<Uint8List> decrypt(Uint8List ct) async {
    if (ct.length > noiseMaxMessage) throw NoiseException('message too large');
    final pt = await _dec(_recvKey, _recvN, const [], ct);
    _recvN++; // only advance on success
    return pt;
  }
}

String _protoName(bool psk) => psk
    ? 'Noise_IKpsk2_25519_ChaChaPoly_SHA256'
    : 'Noise_IK_25519_ChaChaPoly_SHA256';

void _checkPsk(Uint8List? psk) {
  if (psk != null && psk.length != 32) {
    throw ArgumentError('psk must be 32 bytes');
  }
}

class NoiseInitiator {
  final _Sym _sym;
  final NoiseKeyPair _s;
  final NoiseKeyPair _e;
  final Uint8List _rs;
  final Uint8List? _psk;
  NoiseInitiator._(this._sym, this._s, this._e, this._rs, this._psk);

  /// Returns the initiator state and message 1 (`-> e, es, s, ss`).
  static Future<(NoiseInitiator, Uint8List)> start({
    required NoiseKeyPair staticKey,
    required Uint8List remoteStatic,
    Uint8List? psk,
    Uint8List? payload,
  }) async {
    _checkPsk(psk);
    final sym = await _Sym.init(_protoName(psk != null));
    await sym.mixHash(noisePrologue.codeUnits);
    await sym.mixHash(remoteStatic);
    final e = await NoiseKeyPair.generate();
    final out = BytesBuilder()..add(e.pub);
    await sym.mixHash(e.pub);
    if (psk != null) await sym.mixKey(e.pub);
    await sym.mixKey(await _dhFn(e, remoteStatic)); // es
    out.add(await sym.encryptAndHash(staticKey.pub));
    await sym.mixKey(await _dhFn(staticKey, remoteStatic)); // ss
    out.add(await sym.encryptAndHash(payload ?? Uint8List(0)));
    return (
      NoiseInitiator._(sym, staticKey, e, remoteStatic, psk),
      out.toBytes(),
    );
  }

  /// Consumes message 2 (`<- e, ee, se`), returns the session and payload.
  Future<(NoiseSession, Uint8List)> finish(Uint8List msg2) async {
    if (msg2.length < _dh + _tag) throw NoiseException('short message 2');
    final re = msg2.sublist(0, _dh);
    await _sym.mixHash(re);
    if (_psk != null) await _sym.mixKey(re);
    await _sym.mixKey(await _dhFn(_e, re)); // ee
    await _sym.mixKey(await _dhFn(_s, re)); // se
    if (_psk != null) await _sym.mixKeyAndHash(_psk);
    final payload = await _sym.decryptAndHash(msg2.sublist(_dh));
    final k = await _sym.split();
    return (NoiseSession._(k[0], k[1], _sym.h, _rs), payload);
  }
}

class NoiseResponder {
  final _Sym _sym;
  final Uint8List _re;
  final Uint8List _rs;
  final Uint8List? _psk;
  NoiseResponder._(this._sym, this._re, this._rs, this._psk);

  /// Initiator static key, authenticated but NOT yet trusted. The caller
  /// must decide whether to accept it before calling [respond].
  Uint8List get remoteStatic => _rs;

  /// Payload carried in message 1 (authenticated under the initiator static key).
  late final Uint8List payload1;

  static Future<NoiseResponder> read({
    required NoiseKeyPair staticKey,
    required Uint8List msg1,
    Uint8List? psk,
  }) async {
    _checkPsk(psk);
    if (msg1.length < _dh + _dh + _tag + _tag) {
      throw NoiseException('short message 1');
    }
    final sym = await _Sym.init(_protoName(psk != null));
    await sym.mixHash(noisePrologue.codeUnits);
    await sym.mixHash(staticKey.pub);
    final re = msg1.sublist(0, _dh);
    await sym.mixHash(re);
    if (psk != null) await sym.mixKey(re);
    await sym.mixKey(await _dhFn(staticKey, re)); // es
    final rs = await sym.decryptAndHash(msg1.sublist(_dh, _dh + _dh + _tag));
    await sym.mixKey(await _dhFn(staticKey, rs)); // ss
    final payload = await sym.decryptAndHash(msg1.sublist(_dh + _dh + _tag));
    return NoiseResponder._(sym, re, rs, psk)..payload1 = payload;
  }

  /// Builds message 2 and the session.
  Future<(Uint8List, NoiseSession)> respond({Uint8List? payload}) async {
    final e = await NoiseKeyPair.generate();
    final out = BytesBuilder()..add(e.pub);
    await _sym.mixHash(e.pub);
    if (_psk != null) await _sym.mixKey(e.pub);
    await _sym.mixKey(await _dhFn(e, _re)); // ee
    await _sym.mixKey(await _dhFn(e, _rs)); // se
    if (_psk != null) await _sym.mixKeyAndHash(_psk);
    out.add(await _sym.encryptAndHash(payload ?? Uint8List(0)));
    final k = await _sym.split();
    return (out.toBytes(), NoiseSession._(k[1], k[0], _sym.h, _rs));
  }
}
