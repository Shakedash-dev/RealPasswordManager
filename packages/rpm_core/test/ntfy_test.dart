import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';

import 'package:rpm_core/io.dart';
import 'package:rpm_core/rpm_core.dart';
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
    final sub = relay.subscribe(['rpm-aaaaaaaaaaaaaaaaaaaaaaaaaa']);
    await sub.ready;
    final got = sub.events.first;
    await relay.publish('rpm-aaaaaaaaaaaaaaaaaaaaaaaaaa', 'hello');
    final e = await got;
    expect(e.topic, 'rpm-aaaaaaaaaaaaaaaaaaaaaaaaaa');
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
      final (pc, _) = await RpmClient.pair(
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

      void log(String m) {
        if (Platform.environment['RPM_TRACE'] != null) {
          print('[trace ${DateTime.now().toIso8601String()}] $m');
        }
      }

      Future<String> roundTrip() async {
        log('connect');
        final conn = await relayConnect(relay, outTopic: h2k, inTopic: k2h);
        log('subscribed; handshake (keeper online=${listener.online})');
        final c = await RpmClient.connect(conn, hostKey: hk, keeperPub: pub);
        log('handshake done');
        final created = await c.createEntry({
          'type': 'password',
          'label': 'L${DateTime.now().microsecondsSinceEpoch}',
        }, body: b('pw'));
        final r = await c.revealEntry({
          'entry_id': created.json['entry_id'],
          'mode': 'host',
        }, body: created.body);
        await c.close();
        return utf8.decode(r.body);
      }

      expect(await roundTrip(), 'pw');
      log('drop');
      await server.dropSubscribers();
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      log('after drop: online=${listener.online} subs=${server.subscribers}');
      expect(listener.online, isTrue);
      expect(await roundTrip(), 'pw');
      expect(Uint8List.fromList(pub), rig.keeperKey.pub);
      await listener.stop();
    },
  );
}
