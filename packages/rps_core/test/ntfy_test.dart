import 'dart:convert';
import 'dart:typed_data';

import 'package:rps_core/io.dart';
import 'package:rps_core/rps_core.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  late FakeNtfyServer server;
  late NtfyRelay relay;
  setUp(() async {
    server = await FakeNtfyServer.start();
    relay = NtfyRelay(server.url);
  });
  tearDown(() async {
    relay.close();
    await server.close();
  });

  test('publish reaches a ready subscriber', () async {
    final sub = relay.subscribe(['rps-aaaaaaaaaaaaaaaaaaaaaaaaaa']);
    await sub.ready;
    final got = sub.events.first;
    await relay.publish('rps-aaaaaaaaaaaaaaaaaaaaaaaaaa', 'hello');
    final e = await got;
    expect(e.topic, 'rps-aaaaaaaaaaaaaaaaaaaaaaaaaa');
    expect(e.body, 'hello');
    await sub.close();
  });

  test('429 is retried after Retry-After', () async {
    server.throttleEvery = 1; // first attempt throttled
    final sub = relay.subscribe(['t1']);
    await sub.ready;
    final got = sub.events.first;
    final f = relay.publish('t1', 'x');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    server.throttleEvery = null;
    await f;
    expect((await got).body, 'x');
    await sub.close();
  });

  test('oversize message is an error', () async {
    await expectLater(
      relay.publish('t1', 'x' * 5000),
      throwsA(isA<RelayException>()),
    );
  });

  test('stream drop surfaces as an error', () async {
    final sub = relay.subscribe(['t1']);
    await sub.ready;
    final done = sub.events.toList();
    await server.dropSubscribers();
    await expectLater(done, throwsA(anything));
  });

  test(
    'full pair + reveal over HTTP ntfy, keeper reconnects after drop',
    () async {
      final rig = await Rig.create();
      final listener = RelayKeeperListener(relay, rig.keeper);
      await listener.start();
      final hk = await NoiseKeyPair.generate();
      final invite = PairInvite.generate(relay: server.url);
      final waiter = await InviteWaiter.open(relay, invite);
      await listener.openInvite(invite);
      final pub = await waiter.keeperKeys.first;
      final h2k = randomRelayTopic(), k2h = randomRelayTopic();
      final (pc, _) = await RpsClient.pair(
        await relayConnect(
          relay,
          outTopic: waiter.outTopic,
          inTopic: waiter.inTopic,
        ),
        hostKey: hk,
        keeperPub: pub,
        psk: await invite.psk(),
        hostName: 'laptop',
        helloExtra: {
          'relay': {'h2k': h2k, 'k2h': k2h},
        },
      );
      await pc.close();
      await waiter.close();

      Future<String> roundTrip() async {
        final c = await RpsClient.connect(
          await relayConnect(relay, outTopic: h2k, inTopic: k2h),
          hostKey: hk,
          keeperPub: pub,
        );
        final created = await c.request(Op.create, {
          'type': 'password',
          'label': 'L${DateTime.now().microsecondsSinceEpoch}',
        }, body: b('pw'));
        final r = await c.request(Op.reveal, {
          'entry_id': created.json['entry_id'],
          'mode': 'host',
        }, body: created.body);
        await c.close();
        return utf8.decode(r.body);
      }

      expect(await roundTrip(), 'pw');
      await server.dropSubscribers();
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(listener.online, isTrue);
      expect(await roundTrip(), 'pw');
      expect(Uint8List.fromList(pub), rig.keeperKey.pub);
      await listener.stop();
    },
  );
}
