import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'blob.dart';

/// Protocol v1: one application message = `u32 json_len | json utf8 | body`.
/// Binary payloads (blobs, plaintext) travel in `body`, never inside JSON.
const protocolVersion = 1;
const _maxJson = 64 * 1024;

class ProtocolException implements Exception {
  final String message;
  ProtocolException(this.message);
  @override
  String toString() => 'ProtocolException: $message';
}

class RpmMessage {
  final Map<String, dynamic> json;
  final Uint8List body;
  RpmMessage(this.json, [Uint8List? body]) : body = body ?? Uint8List(0);

  Uint8List encode() {
    final j = utf8.encode(jsonEncode(json));
    if (j.length > _maxJson) throw ProtocolException('json too large');
    final out = Uint8List(4 + j.length + body.length);
    ByteData.sublistView(out).setUint32(0, j.length, Endian.big);
    out.setRange(4, 4 + j.length, j);
    out.setRange(4 + j.length, out.length, body);
    return out;
  }

  static RpmMessage decode(Uint8List b) {
    if (b.length < 4) throw ProtocolException('short message');
    final jl = ByteData.sublistView(b).getUint32(0, Endian.big);
    if (jl > _maxJson || 4 + jl > b.length) {
      throw ProtocolException('bad json length');
    }
    final Object? j;
    try {
      j = jsonDecode(utf8.decode(Uint8List.sublistView(b, 4, 4 + jl)));
    } on FormatException {
      throw ProtocolException('bad json');
    }
    if (j is! Map<String, dynamic>) throw ProtocolException('json not object');
    return RpmMessage(j, Uint8List.fromList(b.sublist(4 + jl)));
  }
}

/// Wire op names.
///
/// The phone never receives or returns a host-released plaintext: the host
/// encrypts and decrypts, the phone only wraps and unwraps the entry's DEK
/// with its Keystore key (ARCHITECTURE.md section 6).
abstract final class Op {
  static const ping = 'ping';

  /// body = new DEK (32 bytes) -> new entry; returns the wrapped DEK.
  static const wrap = 'wrap';

  /// body = blob header -> the entry's DEK (after the user approves).
  static const unwrap = 'unwrap';

  /// body = whole blob -> the phone decrypts and DISPLAYS it (phone_only
  /// entries, `realpm show --show-on-phone`). Nothing comes back.
  static const reveal = 'reveal';

  /// body = blob header -> HPKE(recovery_pub, DEK) for an entry made before
  /// the phrase existed. The DEK itself never leaves the phone.
  static const addRecovery = 'add_recovery';

  /// During a restore session on a new phone: body = the entry's recovery
  /// wrap -> the phone re-keys the entry under a new Keystore key.
  static const restore = 'restore';
  static const totp = 'totp';
  static const delete = 'delete';
  static const pairHello = 'pair_hello';
}

/// Error codes returned in `{"ok":false,"error":{"code":..}}`.
abstract final class ErrorCode {
  static const badRequest = 'bad_request';
  static const unknownEntry = 'unknown_entry';
  static const mismatch = 'mismatch'; // blob does not belong to entry_id
  static const denied = 'denied'; // user said no / biometric failed
  static const rateLimited = 'rate_limited';
  static const policy = 'policy'; // e.g. TOTP seed or phone_only to host
  static const busy = 'busy';
  static const internal = 'internal';
  static const notPaired = 'not_paired';
}

class RpmError implements Exception {
  final String code;
  final String message;
  RpmError(this.code, this.message);
  @override
  String toString() => 'RpmError($code): $message';
}

enum RevealMode { host, phone }

enum Release { host, phoneOnly }

enum AuthLevel { biometric, biometricPin }

const _typeWire = {
  SecretType.password: 'password',
  SecretType.totp: 'totp',
  SecretType.note: 'note',
  SecretType.seedPhrase: 'seed_phrase',
  SecretType.file: 'file',
  SecretType.bytes: 'bytes',
};
const _releaseWire = {Release.host: 'host', Release.phoneOnly: 'phone_only'};
const _authWire = {
  AuthLevel.biometric: 'biometric',
  AuthLevel.biometricPin: 'biometric+pin',
};

T _parse<T>(Map<T, String> m, Object? v, String what) {
  for (final e in m.entries) {
    if (e.value == v) return e.key;
  }
  throw RpmError(ErrorCode.badRequest, 'bad $what: $v');
}

String typeToWire(SecretType t) => _typeWire[t]!;
SecretType typeFromWire(Object? v) => _parse(_typeWire, v, 'type');
String releaseToWire(Release r) => _releaseWire[r]!;
Release releaseFromWire(Object? v) => _parse(_releaseWire, v, 'release');
String authToWire(AuthLevel a) => _authWire[a]!;
AuthLevel authFromWire(Object? v) => _parse(_authWire, v, 'auth');
RevealMode revealModeFromWire(Object? v) =>
    _parse({RevealMode.host: 'host', RevealMode.phone: 'phone'}, v, 'mode');

String hexEncode(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

Uint8List hexDecode(String s) {
  if (s.length.isOdd || !RegExp(r'^[0-9a-fA-F]*$').hasMatch(s)) {
    throw const FormatException('bad hex');
  }
  final out = Uint8List(s.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(s.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

/// Parses a 16-byte entry id from hex, as RpmError on failure.
Uint8List entryIdFromWire(Object? v) {
  if (v is! String || v.length != 32) {
    throw RpmError(ErrorCode.badRequest, 'bad entry_id');
  }
  try {
    return hexDecode(v);
  } on FormatException {
    throw RpmError(ErrorCode.badRequest, 'bad entry_id');
  }
}

RpmMessage okResponse(
  Object? id, [
  Map<String, dynamic>? extra,
  Uint8List? body,
]) => RpmMessage({'id': id, 'ok': true, ...?extra}, body);

RpmMessage errorResponse(Object? id, String code, String message) =>
    RpmMessage({
      'id': id,
      'ok': false,
      'error': {'code': code, 'message': message},
    });

/// Throws [RpmError] if [m] is an error response, else returns it.
RpmMessage checkResponse(RpmMessage m) {
  if (m.json['ok'] == true) return m;
  final e = m.json['error'];
  if (e is Map) {
    throw RpmError('${e['code']}', '${e['message']}');
  }
  throw RpmError(ErrorCode.internal, 'malformed response');
}

/// Number matching without a wire change: both ends derive the same 2-digit
/// code from the Noise handshake hash (channel binding) and the request id.
/// The host prints it, the phone shows it. A request injected by other code
/// on the host runs on a different channel or id, so its code differs from
/// the one in the user's terminal.
Future<String> requestMatchCode(
  List<int> handshakeHash,
  Object? requestId,
) async {
  final h = (await Sha256().hash([
    ...utf8.encode('rpm-match-v1'),
    ...handshakeHash,
    ...utf8.encode('$requestId'),
  ])).bytes;
  final n = ((h[0] << 24) | (h[1] << 16) | (h[2] << 8) | h[3]) & 0x7fffffff;
  return (n % 100).toString().padLeft(2, '0');
}
