import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'framing.dart';
import 'protocol.dart';

/// Manual pairing fallback: the phone shows its address and a 16-character
/// code (80 random bits, base32) that the user types on the computer.
///
/// The code replaces the QR's random 32-byte psk with
/// `SHA-256("rpm-pair-code-v1" | code)`. A fake keeper cannot answer msg2
/// without it (psk2 is mixed in msg2), and a fake host that brute-forces it
/// offline from one msg2 faces 2^80 work inside the 2-minute offer, with
/// five attempts in total. The user still confirms name and match code.
const pairCodeLength = 16;
const _alpha = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';

String pairCodeFromBytes(List<int> b) {
  if (b.length != 10) throw ArgumentError('need 10 bytes');
  var buf = 0, bits = 0;
  final out = StringBuffer();
  for (final x in b) {
    buf = (buf << 8) | x;
    bits += 8;
    while (bits >= 5) {
      bits -= 5;
      out.write(_alpha[(buf >> bits) & 31]);
    }
    buf &= (1 << bits) - 1;
  }
  return out.toString();
}

/// `ABCDEFGHIJKLMNOP` -> `ABCD-EFGH-IJKL-MNOP`.
String formatPairCode(String code) => [
  for (var i = 0; i < code.length; i += 4)
    code.substring(i, i + 4 > code.length ? code.length : i + 4),
].join('-');

/// Accepts lower case, spaces and dashes, and the look-alikes 0/1/8 for
/// O/I/B. Throws [FormatException] if it is not a 16-character code.
String normalizePairCode(String s) {
  final c = s
      .toUpperCase()
      .replaceAll(RegExp(r'[\s-]'), '')
      .replaceAll('0', 'O')
      .replaceAll('1', 'I')
      .replaceAll('8', 'B');
  if (c.length != pairCodeLength ||
      c.split('').any((x) => !_alpha.contains(x))) {
    throw const FormatException(
      'the code is 16 letters and digits, like ABCD-EFGH-2345-WXYZ',
    );
  }
  return c;
}

Future<Uint8List> pairCodePsk(String code) async => Uint8List.fromList(
  (await Sha256().hash([
    ...utf8.encode('rpm-pair-code-v1'),
    ...utf8.encode(normalizePairCode(code)),
  ])).bytes,
);

/// Host side, manual pairing step 1: asks a keeper with an open pairing
/// offer for its static public key. The answer is unauthenticated; the
/// IKpsk2 handshake with the code that follows proves the keeper holds both
/// the code and that key's private half.
Future<Uint8List> fetchKeeperPub(
  FramedConnection conn, {
  Duration timeout = const Duration(seconds: 15),
}) async {
  try {
    conn.writeFrame([ConnectMode.pubRequest.wire]);
    final f = await conn.readFrame(timeout: timeout);
    if (f.length != 32) {
      throw ProtocolException('keeper sent no key (no pairing code open?)');
    }
    return Uint8List.fromList(f);
  } finally {
    await conn.close();
  }
}
