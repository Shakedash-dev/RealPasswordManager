import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// Secret kinds. Wire value is the enum index, never reorder.
enum SecretType { password, totp, note, seedPhrase, file, bytes }

class BlobFormatException implements Exception {
  final String message;
  BlobFormatException(this.message);
  @override
  String toString() => 'BlobFormatException: $message';
}

const _magic = [0x52, 0x50, 0x53, 0x31]; // "RPM1"
const _version = 1;
const defaultChunkSize = 64 * 1024;
const _minChunk = 1024;
const _maxChunk = 16 * 1024 * 1024;
const _tag = 16;
const _prefixLen = 16;
const _maxWrap = 4096;

/// Parsed, authenticated-by-AAD header. [raw] is exactly the bytes bound as AAD.
class BlobHeader {
  final Uint8List entryId; // 16 bytes
  final SecretType type;
  final int chunkSize;
  final Uint8List wrappedDek;
  final Uint8List? recoveryWrap;
  final Uint8List streamPrefix; // 16 bytes
  final Uint8List raw;

  BlobHeader._(
    this.entryId,
    this.type,
    this.chunkSize,
    this.wrappedDek,
    this.recoveryWrap,
    this.streamPrefix,
    this.raw,
  );

  /// Bytes the keeper binds as AAD when wrapping the DEK with the Keystore key.
  static Uint8List wrapAad(Uint8List entryId) =>
      Uint8List.fromList([..._magic, _version, ...entryId]);
}

final _aead = Xchacha20.poly1305Aead();

Uint8List _u32(int v) =>
    (ByteData(4)..setUint32(0, v, Endian.big)).buffer.asUint8List();
Uint8List _u16(int v) =>
    (ByteData(2)..setUint16(0, v, Endian.big)).buffer.asUint8List();

Uint8List _nonce(Uint8List prefix, int counter) {
  final n = Uint8List(24)..setRange(0, _prefixLen, prefix);
  ByteData.sublistView(n).setUint64(_prefixLen, counter, Endian.big);
  return n;
}

Uint8List _chunkAad(Uint8List header, bool last) =>
    Uint8List.fromList([...header, last ? 1 : 0]);

/// Encrypts [plaintext] under [dek] and returns the full blob bytes.
Future<Uint8List> sealBlob({
  required Uint8List entryId,
  required SecretType type,
  required Uint8List wrappedDek,
  required Uint8List dek,
  required Uint8List plaintext,
  Uint8List? recoveryWrap,
  int chunkSize = defaultChunkSize,
}) async {
  if (entryId.length != 16) throw ArgumentError('entryId must be 16 bytes');
  if (dek.length != 32) throw ArgumentError('dek must be 32 bytes');
  if (chunkSize < _minChunk || chunkSize > _maxChunk) {
    throw ArgumentError('chunkSize out of range');
  }
  if (wrappedDek.length > _maxWrap || (recoveryWrap?.length ?? 0) > _maxWrap) {
    throw ArgumentError('wrap too large');
  }
  final prefix = Uint8List.fromList(
    SecretKeyData.random(length: _prefixLen).bytes,
  );

  final rec = recoveryWrap ?? Uint8List(0);
  final header = Uint8List.fromList([
    ..._magic,
    _version,
    ...entryId,
    type.index,
    ..._u32(chunkSize),
    ..._u16(wrappedDek.length),
    ...wrappedDek,
    ..._u16(rec.length),
    ...rec,
    ...prefix,
  ]);

  final out = BytesBuilder(copy: false)..add(header);
  final key = SecretKey(dek);
  final total = plaintext.length;
  final nChunks = total == 0 ? 1 : (total + chunkSize - 1) ~/ chunkSize;
  for (var i = 0; i < nChunks; i++) {
    final start = i * chunkSize;
    final end = (start + chunkSize) > total ? total : start + chunkSize;
    final last = i == nChunks - 1;
    final box = await _aead.encrypt(
      plaintext.sublist(start, end),
      secretKey: key,
      nonce: _nonce(prefix, i),
      aad: _chunkAad(header, last),
    );
    final ct = Uint8List.fromList([...box.cipherText, ...box.mac.bytes]);
    out.add(_u32(ct.length));
    out.add(ct);
  }
  return out.toBytes();
}

/// Parses the header and returns it with the offset where chunks begin.
(BlobHeader, int) parseBlobHeader(Uint8List b) {
  var p = 0;
  void need(int n) {
    if (p + n > b.length) throw BlobFormatException('truncated header');
  }

  need(5);
  for (var i = 0; i < 4; i++) {
    if (b[i] != _magic[i]) throw BlobFormatException('bad magic');
  }
  if (b[4] != _version) throw BlobFormatException('unsupported version');
  p = 5;
  need(16 + 1 + 4 + 2);
  final entryId = Uint8List.fromList(b.sublist(p, p + 16));
  p += 16;
  final typeIdx = b[p++];
  if (typeIdx >= SecretType.values.length) {
    throw BlobFormatException('bad type');
  }
  final bd = ByteData.sublistView(b);
  final chunkSize = bd.getUint32(p, Endian.big);
  p += 4;
  if (chunkSize < _minChunk || chunkSize > _maxChunk) {
    throw BlobFormatException('bad chunk size');
  }
  final wl = bd.getUint16(p, Endian.big);
  p += 2;
  if (wl == 0 || wl > _maxWrap) throw BlobFormatException('bad wrap length');
  need(wl + 2);
  final wrapped = Uint8List.fromList(b.sublist(p, p + wl));
  p += wl;
  final rl = bd.getUint16(p, Endian.big);
  p += 2;
  if (rl > _maxWrap) throw BlobFormatException('bad recovery length');
  need(rl + _prefixLen);
  final rec = rl == 0 ? null : Uint8List.fromList(b.sublist(p, p + rl));
  p += rl;
  final prefix = Uint8List.fromList(b.sublist(p, p + _prefixLen));
  p += _prefixLen;
  final raw = Uint8List.fromList(b.sublist(0, p));
  return (
    BlobHeader._(
      entryId,
      SecretType.values[typeIdx],
      chunkSize,
      wrapped,
      rec,
      prefix,
      raw,
    ),
    p,
  );
}

/// Decrypts a whole blob. Throws on any tamper, truncation, reorder or trailing data.
Future<Uint8List> openBlob(Uint8List blob, Uint8List dek) async {
  if (dek.length != 32) throw ArgumentError('dek must be 32 bytes');
  final (h, start) = parseBlobHeader(blob);
  final key = SecretKey(dek);
  final bd = ByteData.sublistView(blob);
  final out = BytesBuilder(copy: false);
  var p = start;
  var i = 0;
  var sawLast = false;
  while (p < blob.length) {
    if (sawLast) throw BlobFormatException('data after final chunk');
    if (p + 4 > blob.length) throw BlobFormatException('truncated chunk len');
    final ctLen = bd.getUint32(p, Endian.big);
    p += 4;
    if (ctLen < _tag || ctLen > h.chunkSize + _tag) {
      throw BlobFormatException('bad chunk length');
    }
    if (p + ctLen > blob.length) throw BlobFormatException('truncated chunk');
    final ct = blob.sublist(p, p + ctLen - _tag);
    final mac = blob.sublist(p + ctLen - _tag, p + ctLen);
    p += ctLen;
    // A chunk is "last" iff nothing follows it. A truncated stream makes the
    // real last chunk's flag mismatch and authentication fails.
    final last = p == blob.length;
    try {
      final pt = await _aead.decrypt(
        SecretBox(ct, nonce: _nonce(h.streamPrefix, i), mac: Mac(mac)),
        secretKey: key,
        aad: _chunkAad(h.raw, last),
      );
      out.add(pt);
    } on SecretBoxAuthenticationError {
      throw BlobFormatException('authentication failed');
    }
    sawLast = last;
    i++;
  }
  if (!sawLast) throw BlobFormatException('no chunks');
  return out.toBytes();
}

/// Best-effort zeroing of key material or plaintext. Never throws: a buffer
/// may be read-only (Flutter's platform channel returns unmodifiable views on
/// Android), and failing to wipe must not fail the operation.
void wipe(List<int>? b) {
  if (b == null) return;
  try {
    b.fillRange(0, b.length, 0);
  } on UnsupportedError {
    // read-only: nothing we can do from Dart
  }
}
