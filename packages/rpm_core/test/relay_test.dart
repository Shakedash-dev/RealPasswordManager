import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:rpm_core/rpm_core.dart';
import 'package:test/test.dart';

import 'support.dart';

/// Host-side pairing over a relay, as the CLI does it.
Future<({String h2k, String k2h, Uint8List keeperPub})> relayPair(
  Relay relay,
  PairInvite invite,
  NoiseKeyPair hostKey, {
  String name = 'laptop',
  Future<void> Function()? phoneScans,
}) async {
  final waiter = await InviteWaiter.open(relay, invite);
  final h2k = randomRelayTopic(), k2h = randomRelayTopic();
  try {
    final keys = StreamIterator(waiter.keeperKeys);
    if (phoneScans != null) unawaited(phoneScans());
    while (await keys.moveNext().timeout(const Duration(seconds: 5))) {
      final pub = keys.current;
      try {
        final (c, _) = await RpmClient.pair(
          await relayConnect(
            relay,
            outTopic: waiter.outTopic,
            inTopic: waiter.inTopic,
          ),
          hostKey: hostKey,
          keeperPub: pub,
          psk: await invite.psk(),
          hostName: name,
          helloExtra: {
            'relay': {'h2k': h2k, 'k2h': k2h},
          },
        );
        await c.close();
        return (h2k: h2k, k2h: k2h, keeperPub: pub);
      } on RpmError {
        rethrow;
      } catch (_) {
        continue; // a fake key: try the next announcement
      }
    }
    throw StateError('no keeper');
  } finally {
    await waiter.close();
  }
}

void main() {
  group('invite', () {
    test('QR round trip, default and custom relay, typed code', () async {
      final i = PairInvite.generate();
      expect(i.toQr(), startsWith('rpm2:'));
      expect(PairInvite.parse(i.toQr()).code, i.code);
      expect(
        PairInvite.parse(formatPairCode(i.code).toLowerCase()).code,
        i.code,
      );
      final c = PairInvite(i.code, relay: 'https://relay.example');
      final back = PairInvite.parse(c.toQr());
      expect(back.relay, 'https://relay.example');
      expect(await back.psk(), await c.psk());
      expect(await back.topic(), matches(RegExp(r'^rpm-[a-z2-7]{26}$')));
      expect(
        () => PairInvite.parse('rpm2:${i.code}@ftp://x'),
        throwsFormatException,
      );
    });

    test('topics are 128-bit and valid', () {
      final t = randomRelayTopic();
      expect(isRelayTopic(t), isTrue);
      expect(isRelayTopic('rpm-short'), isFalse);
      expect(randomRelayTopic(), isNot(t));
    });
  });

  group('over the relay', () {
    late MemoryRelay relay;
    late Rig rig;
    late RelayKeeperListener listener;
    late NoiseKeyPair hk;

    setUp(() async {
      relay = MemoryRelay();
      rig = await Rig.create();
      listener = RelayKeeperListener(relay, rig.keeper);
      await listener.start();
      hk = await NoiseKeyPair.generate();
    });
    tearDown(() => listener.stop());

    Future<({String h2k, String k2h, Uint8List keeperPub})> pair() {
      final invite = PairInvite.generate();
      return relayPair(
        relay,
        invite,
        hk,
        phoneScans: () => listener.openInvite(invite),
      );
    }

    Future<RpmClient> session(String h2k, String k2h) async =>
        RpmClient.connect(
          await relayConnect(relay, outTopic: h2k, inTopic: k2h),
          hostKey: hk,
          keeperPub: rig.keeperKey.pub,
        );

    test('pair, then create and reveal, all through the relay', () async {
      final p = await pair();
      expect(p.keeperPub, rig.keeperKey.pub);
      expect(rig.ui.confirms.single.action, PromptAction.pair);
      expect(rig.ui.confirms.single.label, 'laptop');
      final host = rig.keeper.state.hosts.values.single;
      expect(host.relayIn, p.h2k);
      expect(host.relayOut, p.k2h);

      final c = await session(p.h2k, p.k2h);
      final created = await c.createEntry({
        'type': 'password',
        'label': 'GitHub',
      }, body: b('hunter2'));
      final r = await c.revealEntry({
        'entry_id': created.json['entry_id'],
        'mode': 'host',
      }, body: created.body);
      expect(utf8.decode(r.body), 'hunter2');
      await c.close();
    });

    test(
      'large file: data stays off the relay, except to show on phone',
      () async {
        final p = await pair();
        final c = await session(p.h2k, p.k2h);
        final big = Uint8List.fromList(
          List.generate(100000, (i) => 0x61 + i % 26),
        );
        final created = await c.createEntry({
          'type': 'file',
          'label': 'blob',
        }, body: big);
        final before = relay.published;
        final r = await c.revealEntry({
          'entry_id': created.json['entry_id'],
          'mode': 'host',
        }, body: created.body);
        expect(r.body, big);
        // Only the header goes to the phone and only the key comes back: the
        // 100 KB never crosses the relay (it would be ~45 messages each way).
        expect(relay.published - before, lessThan(6));
        // Showing it on the phone sends the whole blob, chunked under the
        // 4096-byte limit (MemoryRelay throws on anything larger).
        await c.revealEntry({
          'entry_id': created.json['entry_id'],
          'mode': 'phone',
        }, body: created.body);
        expect(rig.ui.shown.single.$2, utf8.decode(big));
        await c.close();
      },
    );

    test('two sessions at once', () async {
      final p = await pair();
      final a = await session(p.h2k, p.k2h);
      final b2 = await session(p.h2k, p.k2h);
      final r = await Future.wait([
        a.request(Op.ping, {}),
        b2.request(Op.ping, {}),
      ]);
      expect(r.every((m) => m.json['ok'] == true), isTrue);
      await a.close();
      await b2.close();
    });

    test('unknown host on a known topic gets nothing back', () async {
      final p = await pair();
      final stranger = await NoiseKeyPair.generate();
      final before = relay.published;
      await expectLater(
        RpmClient.connect(
          await relayConnect(relay, outTopic: p.h2k, inTopic: p.k2h),
          hostKey: stranger,
          keeperPub: rig.keeperKey.pub,
        ).timeout(const Duration(milliseconds: 500)),
        throwsA(anything),
      );
      // Only the stranger's own messages were published; no msg2.
      expect(relay.published - before, lessThanOrEqualTo(2));
      // (msg1 and the stranger's own close; nothing from the keeper)
      expect(rig.ui.confirms, hasLength(1)); // just the pairing
    });

    test('a fake keeper key announced first is skipped', () async {
      final invite = PairInvite.generate();
      final fake = await NoiseKeyPair.generate();
      final p = await relayPair(
        relay,
        invite,
        hk,
        phoneScans: () async {
          final base = await invite.topic();
          // Attacker who somehow knows the topic races the real phone.
          await relay.publish(
            '$base-k',
            jsonEncode({'v': 2, 'keeper_pub': hexEncode(fake.pub)}),
          );
          await listener.openInvite(invite);
        },
      );
      expect(p.keeperPub, rig.keeperKey.pub);
      expect(rig.keeper.state.hosts, hasLength(1));
    });

    test('wrong invite code cannot pair', () async {
      final invite = PairInvite.generate();
      final other = PairInvite.generate();
      await expectLater(
        relayPair(
          relay,
          invite,
          hk,
          phoneScans: () async {
            // Phone scanned a different code: different topic, never meets.
            await listener.openInvite(other);
          },
        ),
        throwsA(anything),
      );
      expect(rig.keeper.state.hosts, isEmpty);
      expect(rig.ui.confirms, isEmpty);
    });

    test('relay drop: listener reconnects and serves again', () async {
      final p = await pair();
      final statuses = <bool>[];
      await listener.stop();
      listener = RelayKeeperListener(relay, rig.keeper, onStatus: statuses.add);
      await listener.start();
      await relay.disconnectAll();
      // Backoff is 1 s on the first retry.
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(listener.online, isTrue);
      expect(statuses, containsAllInOrder([true, false, true]));
      final c = await session(p.h2k, p.k2h);
      expect((await c.request(Op.ping, {})).json['ok'], isTrue);
      await c.close();
    });

    test('a refused keeper reply shows up as lastError, then clears', () async {
      final p = await pair();
      final statuses = <bool>[];
      await listener.stop();
      listener = RelayKeeperListener(relay, rig.keeper, onStatus: statuses.add);
      await listener.start();
      relay.failWith = (t) => t == p.k2h ? StateError('quota') : null;
      await expectLater(
        session(p.h2k, p.k2h).timeout(const Duration(milliseconds: 500)),
        throwsA(anything),
      );
      expect(listener.lastError, isA<StateError>());
      expect(listener.online, isTrue, reason: 'still subscribed');
      relay.failWith = null;
      final c = await session(p.h2k, p.k2h);
      expect((await c.request(Op.ping, {})).json['ok'], isTrue);
      expect(listener.lastError, isNull);
      await c.close();
    });

    test(
      'sessions left open (no close message) do not lock the host out',
      () async {
        final p = await pair();
        // Twice the per-topic limit of sessions that never say goodbye.
        for (var i = 0; i < 2 * listener.maxSessionsPerTopic; i++) {
          final conn = await relayConnect(
            relay,
            outTopic: p.h2k,
            inTopic: p.k2h,
          );
          final c = RpmClient.deferred(
            conn,
            hostKey: hk,
            keeperPub: rig.keeperKey.pub,
            tokens: MemoryTokens(),
            now: rig.clock.call,
          );
          await c.request(Op.ping, {});
          // No c.close(): as if the process exited first.
        }
        final c = await session(p.h2k, p.k2h);
        expect((await c.request(Op.ping, {})).json['name'], 'Pixel');
        await c.close();
      },
    );

    test('every relay message fits the 4096-byte limit', () async {
      // MemoryRelay throws on oversize bodies, so the large test above
      // already proves it; this checks the bound directly.
      final m = jsonEncode({
        'v': 2,
        's': '0123456789abcdef',
        'n': 999999,
        'd': base64Encode(Uint8List(relayChunkBytes)),
        'c': true,
      });
      expect(utf8.encode(m).length, lessThan(4096));
    });
  });
}
