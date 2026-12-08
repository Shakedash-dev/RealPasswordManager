import 'dart:convert';
import 'dart:typed_data';

import 'package:rpm_core/rpm_core.dart';
import 'package:test/test.dart';

void main() {
  // RFC 6238 Appendix B.
  final seeds = {
    TotpAlgorithm.sha1: '12345678901234567890',
    TotpAlgorithm.sha256: '12345678901234567890123456789012',
    TotpAlgorithm.sha512:
        '1234567890123456789012345678901234567890123456789012345678901234',
  };
  final vectors = <int, List<String>>{
    59: ['94287082', '46119246', '90693936'],
    1111111109: ['07081804', '68084774', '25091201'],
    1111111111: ['14050471', '67062674', '99943326'],
    1234567890: ['89005924', '91819424', '93441116'],
    2000000000: ['69279037', '90698825', '38618901'],
    20000000000: ['65353130', '77737706', '47863826'],
  };
  vectors.forEach((t, codes) {
    for (final alg in TotpAlgorithm.values) {
      test('RFC 6238 t=$t $alg', () async {
        final p = TotpParams(
          Uint8List.fromList(utf8.encode(seeds[alg]!)),
          digits: 8,
          algorithm: alg,
        );
        final c = await totpAt(
          p,
          DateTime.fromMillisecondsSinceEpoch(t * 1000, isUtc: true),
        );
        expect(c.code, codes[alg.index]);
      });
    }
  });

  test('base32 + otpauth parsing', () async {
    expect(
      utf8.decode(base32Decode('GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ')),
      '12345678901234567890',
    );
    expect(
      utf8.decode(base32Decode('gezd gnbv gy3t qojq gezd gnbv gy3t qojq')),
      '12345678901234567890',
    );
    final p = TotpParams.parse(
      'otpauth://totp/Ex:alice?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&digits=8&period=30&algorithm=SHA1&issuer=Ex',
    );
    final c = await totpAt(
      p,
      DateTime.fromMillisecondsSinceEpoch(59000, isUtc: true),
    );
    expect(c.code, '94287082');
    expect(c.validForSeconds, 1);
    final bare = TotpParams.parse('GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ');
    expect(bare.digits, 6);
  });

  test('rejects garbage', () {
    for (final s in [
      '',
      '1!!!',
      'otpauth://hotp/x?secret=GEZD',
      'otpauth://totp/x',
      'otpauth://totp/x?secret=GEZD&digits=12',
      'otpauth://totp/x?secret=GEZD&algorithm=MD5',
    ]) {
      expect(() => TotpParams.parse(s), throwsFormatException, reason: s);
    }
  });
}
