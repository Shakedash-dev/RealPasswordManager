import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rps_core/io.dart';
import 'package:rps_core/rps_core.dart';
import 'package:rps_keeper/keeper_controller.dart';

import 'fakes.dart';

class _AutoUi implements KeeperUi {
  @override
  Future<bool> confirm(Prompt p) async => true;
  @override
  Future<Uint8List?> inputSecret(Prompt p) async => null;
  @override
  Future<void> showSecret(Prompt p, Uint8List plaintext) async {}
}

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('keeper'));
  tearDown(() => dir.delete(recursive: true));

  KeeperController make(FakePlatform p, SoftwareVault v) => KeeperController(
    platform: p,
    vault: v,
    ui: _AutoUi(),
    port: 0,
    bindAddress: '127.0.0.1',
  );

  test(
    'init creates wrapped static key, persists state, survives restart',
    () async {
      final p = FakePlatform(dir.path);
      final vault = SoftwareVault();
      final c = make(p, vault);
      await c.init();
      expect(c.running, isTrue);
      expect(p.serviceStatus, contains('Listening'));
      final keyFile = File('${dir.path}/keeper_key.bin');
      expect(keyFile.existsSync(), isTrue);
      // Stored wrapped, not raw.
      expect(keyFile.readAsBytesSync(), isNot(c.keeper.staticKey.priv));
      final pub = Uint8List.fromList(c.staticPub);

      // Pair a host + create an entry over real TCP.
      final offer = await c.startPairing();
      final q = PairingOffer.parseQr(offer.toQr());
      final hk = await NoiseKeyPair.generate();
      final (client, _) = await RpsClient.pair(
        await connectTcp('127.0.0.1', c.boundPort),
        hostKey: hk,
        keeperPub: q.pub,
        psk: q.psk,
        hostName: 'lap',
      );
      final r = await client.request(Op.create, {
        'type': 'password',
        'label': 'G',
      }, body: Uint8List.fromList(utf8.encode('pw')));
      await client.close();
      expect(
        File('${dir.path}/state.json').readAsStringSync(),
        isNot(contains('"pw"')),
      );
      await c.stop();
      expect(p.serviceStatus, isNull);

      // Restart: same identity, same registry, entry still decrypts.
      final c2 = make(p, vault);
      await c2.init();
      expect(c2.staticPub, pub);
      expect(c2.entries.single.label, 'G');
      expect(c2.hosts.single.name, 'lap');
      final s = await RpsClient.connect(
        await connectTcp('127.0.0.1', c2.boundPort),
        hostKey: hk,
        keeperPub: pub,
      );
      final back = await s.request(Op.reveal, {
        'entry_id': r.json['entry_id'],
      }, body: r.body);
      expect(utf8.decode(back.body), 'pw');
      await s.close();
      await c2.stop();
    },
  );

  test('phone-side policy change and delete', () async {
    final p = FakePlatform(dir.path);
    final vault = SoftwareVault();
    final c = make(p, vault);
    await c.init();
    final offer = await c.startPairing();
    final hk = await NoiseKeyPair.generate();
    final (client, _) = await RpsClient.pair(
      await connectTcp('127.0.0.1', c.boundPort),
      hostKey: hk,
      keeperPub: offer.keeperPub,
      psk: offer.psk,
      hostName: 'lap',
    );
    final r = await client.request(Op.create, {
      'type': 'password',
      'label': 'G',
    }, body: Uint8List.fromList(utf8.encode('pw')));
    final e = c.entries.single;
    await c.setPolicy(e, e.policy.copyWith(release: Release.phoneOnly));
    final rev = await client.request(Op.reveal, {
      'entry_id': r.json['entry_id'],
    }, body: r.body);
    expect(rev.body, isEmpty);
    expect(rev.json['shown_on_phone'], isTrue);

    p.authAnswer = false;
    expect(await c.deleteEntry(e), isFalse);
    expect(c.entries, hasLength(1));
    p.authAnswer = true;
    expect(await c.deleteEntry(e), isTrue);
    expect(c.entries, isEmpty);
    expect(await vault.containsKey(e.alias), isFalse);
    await client.close();
    await c.stop();
  });

  test(
    'audit log persists, verifies, and flags tampering on restart',
    () async {
      final p = FakePlatform(dir.path);
      final vault = SoftwareVault();
      final c = make(p, vault);
      await c.init();
      final offer = await c.startPairing();
      final hk = await NoiseKeyPair.generate();
      final (client, _) = await RpsClient.pair(
        await connectTcp('127.0.0.1', c.boundPort),
        hostKey: hk,
        keeperPub: offer.keeperPub,
        psk: offer.psk,
        hostName: 'lap',
      );
      await client.request(Op.create, {
        'type': 'password',
        'label': 'G',
      }, body: Uint8List.fromList(utf8.encode('pw')));
      await client.close();
      await c.flushAudit();
      expect(c.audit.records.map((r) => r.event.action), ['pair', 'create']);
      await c.stop();

      final c2 = make(p, vault);
      await c2.init();
      expect(c2.audit.records, hasLength(2));
      expect(c2.auditIntact, isTrue);
      await c2.stop();

      final f = File('${dir.path}/audit.jsonl');
      f.writeAsStringSync(
        f.readAsStringSync().replaceFirst('"l":"G"', '"l":"H"'),
      );
      final c3 = make(p, vault);
      await c3.init();
      expect(c3.auditIntact, isFalse);
      await c3.stop();
    },
  );

  test('recovery: phone generates key, stores only the public half', () async {
    final p = FakePlatform(dir.path);
    final c = make(p, SoftwareVault());
    await c.init();
    final (k, text) = await c.newRecoveryKey();
    expect(
      c.keeper.state.recoveryPub,
      isNull,
      reason: 'nothing stored before confirm',
    );
    await c.enableRecovery(k.pk);
    expect(c.recoveryFingerprintText, await recoveryFingerprint(k.pk));
    final state = File('${dir.path}/state.json').readAsStringSync();
    expect(state, contains(hexEncode(k.pk)));
    expect(state, isNot(contains(hexEncode(k.sk))));
    expect(await decodeRecoveryKey(text), k.sk);
    await c.disableRecovery();
    expect(c.keeper.state.recoveryPub, isNull);
    await c.stop();
  });

  group('pickLanAddress', () {
    test('Wi-Fi beats mobile data', () {
      expect(
        pickLanAddress([
          ('rmnet_data0', '10.56.1.2'),
          ('wlan0', '192.168.1.5'),
        ]),
        '192.168.1.5',
      );
    });
    test('hotspot is used when Wi-Fi is off, mobile data never', () {
      expect(
        pickLanAddress([
          ('rmnet_data1', '10.1.2.3'),
          ('swlan0', '192.168.43.1'),
        ]),
        '192.168.43.1',
      );
      expect(pickLanAddress([('rmnet_data0', '10.1.2.3')]), isNull);
      expect(
        pickLanAddress([('ccmni0', '10.1.2.3'), ('tun0', '10.8.0.2')]),
        isNull,
      );
    });
    test('USB tethering', () {
      expect(pickLanAddress([('rndis0', '192.168.42.129')]), '192.168.42.129');
    });
  });
}
