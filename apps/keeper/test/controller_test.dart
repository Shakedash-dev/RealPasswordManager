import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rps_core/io.dart';
import 'package:rps_core/rps_core.dart';
import 'package:rps_keeper/keeper_controller.dart';

import 'fakes.dart';
import 'relay_host.dart';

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
  late MemoryRelay relay;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('keeper');
    relay = MemoryRelay();
  });
  tearDown(() => dir.delete(recursive: true));

  KeeperController make(FakePlatform p, SoftwareVault v) => KeeperController(
    platform: p,
    vault: v,
    ui: _AutoUi(),
    relayFactory: (_) => relay,
  );

  test(
    'init creates wrapped static key, persists state, survives restart',
    () async {
      final p = FakePlatform(dir.path);
      final vault = SoftwareVault();
      final c = make(p, vault);
      await c.init();
      expect(c.running, isTrue);
      expect(p.serviceStatus, contains('Ready'));
      final keyFile = File('${dir.path}/keeper_key.bin');
      expect(keyFile.existsSync(), isTrue);
      // Stored wrapped, not raw.
      expect(keyFile.readAsBytesSync(), isNot(c.keeper.staticKey.priv));
      final pub = Uint8List.fromList(c.staticPub);

      // Pair a host + create an entry through the relay.
      final (host, client) = await pairController(c, relay, name: 'lap');
      expect(host.keeperPub, pub);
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
      expect(c2.hosts.single.relayIn, host.h2k);
      final s = await host.connect();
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
    final (_, client) = await pairController(c, relay, name: 'lap');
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
      final (_, client) = await pairController(c, relay, name: 'lap');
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

  test('online once subscribed; bad code is a FormatException', () async {
    final c = make(FakePlatform(dir.path), SoftwareVault());
    await c.init();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(c.online, isTrue);
    await expectLater(c.pairWithCode('not a code'), throwsFormatException);
    await expectLater(
      c.pairWithCode('rps2:${PairInvite.generate().code}@ftp://x'),
      throwsFormatException,
    );
    await c.stop();
    expect(c.online, isFalse);
  });

  test(
    'a QR naming another relay switches the phone to it, persisted',
    () async {
      final urls = <String>[];
      final relays = <String, MemoryRelay>{};
      KeeperController mk() => KeeperController(
        platform: FakePlatform(dir.path),
        vault: SoftwareVault(),
        ui: _AutoUi(),
        relayFactory: (u) {
          urls.add(u);
          return relays.putIfAbsent(u, MemoryRelay.new);
        },
      );
      final c = mk();
      await c.init();
      expect(urls, [defaultRelay]);
      final own = relays.putIfAbsent('https://relay.example', MemoryRelay.new);
      final invite = PairInvite(
        PairInvite.generate().code,
        relay: 'https://relay.example',
      );
      final waiter = await InviteWaiter.open(own, invite);
      await c.pairWithCode(invite.toQr());
      expect(c.relayUrl, 'https://relay.example');
      expect(urls.last, 'https://relay.example');
      final pub = await waiter.keeperKeys.first.timeout(
        const Duration(seconds: 5),
      );
      expect(pub, c.staticPub);
      await waiter.close();
      await c.stop();
      final c2 = mk();
      await c2.init();
      expect(c2.relayUrl, 'https://relay.example');
      expect(urls.last, 'https://relay.example');
      await c2.stop();
    },
  );

  test('relay refusing replies is visible, and clears', () async {
    final c = make(FakePlatform(dir.path), SoftwareVault());
    await c.init();
    final (host, cl) = await pairController(c, relay);
    await cl.close();
    var notified = 0;
    c.addListener(() => notified++);
    relay.failWith = (t) => t == host.k2h
        ? RelayException('relay daily quota reached (limit reached)')
        : null;
    await expectLater(
      host.connect().timeout(const Duration(milliseconds: 500)),
      throwsA(anything),
    );
    expect(c.relayError, contains('daily quota'));
    expect(notified, greaterThan(0));
    relay.failWith = null;
    final s = await host.connect();
    await s.request(Op.ping, {});
    expect(c.relayError, isNull);
    await s.close();
    await c.stop();
  });
}
