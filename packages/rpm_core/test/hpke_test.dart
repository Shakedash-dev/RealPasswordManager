import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:rpm_core/rpm_core.dart';
import 'package:test/test.dart';

Uint8List _h(String s) => hexDecode(s);

void main() {
  final v = jsonDecode(
    File('test/hpke_vector.json').readAsStringSync(),
  ) as Map<String, dynamic>;

  test('RFC 9180 A.2.1 DeriveKeyPair', () async {
    final r = await HpkeKeyPair.derive(_h(v['ikmR']));
    expect(hexEncode(r.sk), v['skRm']);
    expect(hexEncode(r.pk), v['pkRm']);
    final e = await HpkeKeyPair.derive(_h(v['ikmE']));
    expect(hexEncode(e.sk), v['skEm']);
    expect(hexEncode(e.pk), v['pkEm']);
  });

  test('RFC 9180 A.2.1 key schedule and first encryption', () async {
    final e = await HpkeKeyPair.fromPrivate(_h(v['skEm']));
    final s = await hpkeSetupSenderForTest(_h(v['pkRm']), _h(v['info']), e);
    expect(hexEncode(s.enc), v['enc']);
    expect(hexEncode(s.sharedSecret), v['shared_secret']);
    expect(hexEncode(s.key), v['key']);
    expect(hexEncode(s.nonce), v['base_nonce']);
    final enc0 = (v['encryptions'] as List).first as Map<String, dynamic>;
    expect(enc0['nonce'], v['base_nonce']);
    final sealed = await hpkeSeal(
      _h(v['pkRm']),
      _h(v['info']),
      _h(enc0['aad']),
      _h(enc0['pt']),
      ephemeral: e,
    );
    expect(hexEncode(sealed.sublist(32)), enc0['ct']);
    final r = await HpkeKeyPair.fromPrivate(_h(v['skRm']));
    final pt = await hpkeOpen(r, _h(v['info']), _h(enc0['aad']), sealed);
    expect(hexEncode(pt), enc0['pt']);
  });

  test('open rejects wrong key, info, aad and tamper', () async {
    final r = await HpkeKeyPair.generate();
    final other = await HpkeKeyPair.generate();
    final sealed = await hpkeSeal(r.pk, [1], [2], [3, 4, 5]);
    expect(await hpkeOpen(r, [1], [2], sealed), [3, 4, 5]);
    for (final f in [
      () => hpkeOpen(other, [1], [2], sealed),
      () => hpkeOpen(r, [9], [2], sealed),
      () => hpkeOpen(r, [1], [9], sealed),
      () => hpkeOpen(r, [1], [2], Uint8List.fromList(sealed)..[40] ^= 1),
      () => hpkeOpen(r, [1], [2], Uint8List.fromList(sealed)..[0] ^= 1),
      () => hpkeOpen(r, [1], [2], Uint8List(20)),
    ]) {
      await expectLater(f(), throwsA(isA<HpkeException>()));
    }
  });

  group('recovery key text', () {
    test('roundtrip, tolerant parsing, checksum catches typos', () async {
      final k = await HpkeKeyPair.generate();
      final s = await encodeRecoveryKey(k.sk);
      expect(s.replaceAll('-', '').length, 56);
      expect(await decodeRecoveryKey(s), k.sk);
      expect(
        await decodeRecoveryKey(s.toLowerCase().replaceAll('-', ' ')),
        k.sk,
      );
      // Flip one character.
      final i = 10;
      final c = s[i] == 'A' ? 'B' : 'A';
      final typo = s.substring(0, i) + c + s.substring(i + 1);
      await expectLater(
        decodeRecoveryKey(typo),
        throwsA(isA<RecoveryException>()),
      );
      await expectLater(
        decodeRecoveryKey('ABCD'),
        throwsA(isA<RecoveryException>()),
      );
      await expectLater(
        decodeRecoveryKey('!!!!'),
        throwsA(isA<RecoveryException>()),
      );
    });

    test('base32 encode matches decoder', () {
      for (var n = 1; n < 40; n++) {
        final d = List.generate(n, (i) => (i * 37 + n) & 0xff);
        final dec = base32Decode(base32Encode(d));
        expect(dec.sublist(0, n), d);
      }
      expect(
        base32Encode(utf8.encode('12345678901234567890')),
        'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ',
      );
    });

    test('fingerprint is stable and short', () async {
      final k = await HpkeKeyPair.generate();
      final f = await recoveryFingerprint(k.pk);
      expect(f, matches(RegExp(r'^[A-Z2-7]{4}-[A-Z2-7]{4}$')));
      expect(await recoveryFingerprint(k.pk), f);
    });
  });
}
