import 'dart:typed_data';

import 'package:rps_core/rps_core.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  group('code format', () {
    test('80 bits -> 16 base32 chars, grouped by 4', () {
      final c = pairCodeFromBytes(List.filled(10, 0xff));
      expect(c, '7777777777777777');
      expect(pairCodeFromBytes(List.filled(10, 0)), 'AAAAAAAAAAAAAAAA');
      expect(formatPairCode('ABCDEFGHIJKLMNOP'), 'ABCD-EFGH-IJKL-MNOP');
    });

    test('normalize: case, dashes, spaces, look-alikes', () {
      expect(normalizePairCode('abcd-efgh ijkl-mnop'), 'ABCDEFGHIJKLMNOP');
      expect(normalizePairCode('0018-AAAA-AAAA-AAAA'), 'OOIBAAAAAAAAAAAA');
      expect(() => normalizePairCode('ABCD-EFGH'), throwsFormatException);
      expect(
        () => normalizePairCode('ABCD-EFGH-IJKL-MNO9'),
        throwsFormatException,
      );
    });

    test('psk does not depend on formatting', () async {
      expect(
        await pairCodePsk('abcd efgh ijkl mnop'),
        await pairCodePsk('ABCD-EFGH-IJKL-MNOP'),
      );
      expect(
        await pairCodePsk('ABCD-EFGH-IJKL-MNOP'),
        isNot(await pairCodePsk('ABCD-EFGH-IJKL-MNOQ')),
      );
    });

    test('each offer gets a fresh code', () async {
      final r = await Rig.create();
      final a = r.keeper.startPairing(address: 'x:1').code;
      final b = r.keeper.startPairing(address: 'x:1').code;
      expect(a, hasLength(16));
      expect(a, isNot(b));
    });
  });

  group('manual pairing', () {
    Future<(RpsClient, RpsMessage)> pairByCode(
      Rig r,
      String code, {
      Uint8List? pub,
    }) async {
      final hk = await NoiseKeyPair.generate();
      final keeperPub = pub ?? await fetchKeeperPub(r.connect());
      return RpsClient.pair(
        r.connect(),
        hostKey: hk,
        keeperPub: keeperPub,
        psk: await pairCodePsk(code),
        pskFromCode: true,
        hostName: 'typed-laptop',
      );
    }

    test('address + code pairs, same confirmation as the QR', () async {
      final r = await Rig.create();
      final offer = r.keeper.startPairing(address: '127.0.0.1:1');
      final (c, resp) = await pairByCode(r, offer.code.toLowerCase());
      expect(resp.json['name'], 'Pixel');
      expect(r.ui.confirms.single.action, PromptAction.pair);
      expect(r.ui.confirms.single.label, 'typed-laptop');
      expect(r.ui.confirms.single.matchCode, hasLength(2));
      expect(r.keeper.state.hosts, hasLength(1));
      expect(r.keeper.activeOffer, isNull, reason: 'single use');
      await c.close();
    });

    test('fetched key is the keeper key', () async {
      final r = await Rig.create();
      r.keeper.startPairing(address: 'x:1');
      expect(await fetchKeeperPub(r.connect()), r.keeperKey.pub);
    });

    test('no key without an open pairing offer', () async {
      final r = await Rig.create();
      await expectLater(fetchKeeperPub(r.connect()), throwsA(anything));
    });

    test('wrong code: no pairing, no prompt, offer burns after 5', () async {
      final r = await Rig.create();
      final offer = r.keeper.startPairing(address: 'x:1');
      final wrong = offer.code == 'AAAAAAAAAAAAAAAA'
          ? 'BBBBBBBBBBBBBBBB'
          : 'AAAAAAAAAAAAAAAA';
      for (var i = 0; i < 5; i++) {
        await expectLater(pairByCode(r, wrong), throwsA(anything));
        // The keeper counts the failure when the client hangs up.
        final sw = Stopwatch()..start();
        while (offer.failedAttempts < i + 1) {
          expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      }
      expect(r.ui.confirms, isEmpty);
      expect(r.keeper.state.hosts, isEmpty);
      expect(r.keeper.activeOffer, isNull);
      await expectLater(pairByCode(r, offer.code), throwsA(anything));
    });

    test('QR psk does not work in code mode and vice versa', () async {
      final r = await Rig.create();
      final offer = r.keeper.startPairing(address: 'x:1');
      final hk = await NoiseKeyPair.generate();
      await expectLater(
        RpsClient.pair(
          r.connect(),
          hostKey: hk,
          keeperPub: r.keeperKey.pub,
          psk: offer.psk,
          pskFromCode: true,
          hostName: 'h',
        ),
        throwsA(anything),
      );
      await expectLater(
        RpsClient.pair(
          r.connect(),
          hostKey: hk,
          keeperPub: r.keeperKey.pub,
          psk: await pairCodePsk(offer.code),
          hostName: 'h',
        ),
        throwsA(anything),
      );
      expect(r.keeper.state.hosts, isEmpty);
    });

    test('a fake key from a man in the middle fails the handshake', () async {
      final r = await Rig.create();
      final offer = r.keeper.startPairing(address: 'x:1');
      final fake = await NoiseKeyPair.generate();
      await expectLater(
        pairByCode(r, offer.code, pub: fake.pub),
        throwsA(anything),
      );
      expect(r.ui.confirms, isEmpty);
    });
  });
}
