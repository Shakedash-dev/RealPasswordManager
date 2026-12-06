import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

enum TotpAlgorithm { sha1, sha256, sha512 }

/// TOTP parameters. Stored encrypted in the blob as an otpauth:// URI (or a
/// bare base32 secret), so digits/period/algorithm are authenticated too.
class TotpParams {
  final Uint8List secret;
  final int digits;
  final int period;
  final TotpAlgorithm algorithm;
  TotpParams(
    this.secret, {
    this.digits = 6,
    this.period = 30,
    this.algorithm = TotpAlgorithm.sha1,
  }) {
    if (secret.isEmpty) throw const FormatException('empty TOTP secret');
    if (digits < 6 || digits > 8) throw const FormatException('bad digits');
    if (period < 1 || period > 3600) throw const FormatException('bad period');
  }

  /// Accepts `otpauth://totp/...?secret=..` or a bare base32 secret.
  static TotpParams parse(String s) {
    s = s.trim();
    if (!s.toLowerCase().startsWith('otpauth://')) {
      return TotpParams(base32Decode(s));
    }
    final u = Uri.parse(s);
    if (u.host.toLowerCase() != 'totp') {
      throw const FormatException('only otpauth://totp is supported');
    }
    final q = u.queryParameters;
    final secret = q['secret'];
    if (secret == null) throw const FormatException('missing secret');
    final alg = switch ((q['algorithm'] ?? 'SHA1').toUpperCase()) {
      'SHA1' => TotpAlgorithm.sha1,
      'SHA256' => TotpAlgorithm.sha256,
      'SHA512' => TotpAlgorithm.sha512,
      _ => throw const FormatException('bad algorithm'),
    };
    return TotpParams(
      base32Decode(secret),
      digits: int.tryParse(q['digits'] ?? '6') ?? -1,
      period: int.tryParse(q['period'] ?? '30') ?? -1,
      algorithm: alg,
    );
  }

  static TotpParams parseBytes(Uint8List b) {
    try {
      return parse(utf8.decode(b));
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('bad TOTP payload');
    }
  }
}

Uint8List base32Decode(String s) {
  const alpha = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
  final clean = s.toUpperCase().replaceAll(RegExp(r'[\s=-]'), '');
  if (clean.isEmpty) throw const FormatException('empty base32');
  final out = <int>[];
  var buf = 0, bits = 0;
  for (final ch in clean.split('')) {
    final v = alpha.indexOf(ch);
    if (v < 0) throw const FormatException('bad base32 character');
    buf = (buf << 5) | v;
    bits += 5;
    if (bits >= 8) {
      bits -= 8;
      out.add((buf >> bits) & 0xff);
    }
    buf &= (1 << bits) - 1;
  }
  return Uint8List.fromList(out);
}

class TotpCode {
  final String code;
  final int validForSeconds;
  TotpCode(this.code, this.validForSeconds);
}

Future<TotpCode> totpAt(TotpParams p, DateTime t) async {
  final secs = t.toUtc().millisecondsSinceEpoch ~/ 1000;
  final counter = secs ~/ p.period;
  final msg = Uint8List(8);
  ByteData.sublistView(msg).setUint64(0, counter, Endian.big);
  final hmac = switch (p.algorithm) {
    TotpAlgorithm.sha1 => Hmac.sha1(),
    TotpAlgorithm.sha256 => Hmac.sha256(),
    TotpAlgorithm.sha512 => Hmac.sha512(),
  };
  final mac = (await hmac.calculateMac(
    msg,
    secretKey: SecretKey(p.secret),
  )).bytes;
  final off = mac.last & 0x0f;
  final bin =
      ((mac[off] & 0x7f) << 24) |
      (mac[off + 1] << 16) |
      (mac[off + 2] << 8) |
      mac[off + 3];
  var mod = 1;
  for (var i = 0; i < p.digits; i++) {
    mod *= 10;
  }
  final code = (bin % mod).toString().padLeft(p.digits, '0');
  return TotpCode(code, p.period - secs % p.period);
}
