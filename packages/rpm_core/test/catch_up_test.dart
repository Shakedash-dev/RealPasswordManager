// A phone that only listens while its app is open (iPhone): the computer's
// request waits in the relay's cache and is answered when the app opens,
// exactly once, and never if it is older than the computer waits.
import 'dart:convert';

import 'package:rpm_core/io.dart';
import 'package:rpm_core/rpm_core.dart';
import 'package:test/test.dart';

import 'relay_test.dart' show relayPair;
import 'support.dart';

void main() {
  late MemoryRelay relay;
  late Rig rig;
  late NoiseKeyPair hk;
  late DateTime clock;
  late Map<String, int> saved;

  RelayKeeperListener listenerNow() => RelayKeeperListener(
    relay,
    rig.keeper,
    catchUp: RelayCatchUp(
      seen: Map.of(saved),
      onChanged: (s) => saved = Map.of(s),
      now: () => clock,
    ),
  );

  setUp(() async {
    clock = DateTime.now();
    relay = MemoryRelay(now: () => clock);
    rig = await Rig.create(wakesOnOpen: true);
    hk = await NoiseKeyPair.generate();
    saved = {};
  });

  Future<({String h2k, String k2h})> pair() async {
    final l = listenerNow();
    await l.start();
    final invite = PairInvite.generate();
    final p = await relayPair(
      relay,
      invite,
      hk,
      phoneScans: () => l.openInvite(invite),
    );
    await l.stop(); // the user leaves the app
    return (h2k: p.h2k, k2h: p.k2h);
  }

  Future<RpmClient> session(({String h2k, String k2h}) p) async =>
      RpmClient.deferred(
        await relayConnect(relay, outTopic: p.h2k, inTopic: p.k2h, cache: true),
        hostKey: hk,
        keeperPub: rig.keeperKey.pub,
        timeout: const Duration(seconds: 10),
      );

  test('pairing and ping say the phone wakes on open', () async {
    final l = listenerNow();
    await l.start();
    final invite = PairInvite.generate();
    final waiter = await InviteWaiter.open(relay, invite);
    await l.openInvite(invite);
    final (c, resp) = await RpmClient.pair(
      await relayConnect(
        relay,
        outTopic: waiter.outTopic,
        inTopic: waiter.inTopic,
      ),
      hostKey: hk,
      keeperPub: await waiter.keeperKeys.first,
      psk: await invite.psk(),
      hostName: 'laptop',
      helloExtra: {
        'relay': {'h2k': randomRelayTopic(), 'k2h': randomRelayTopic()},
      },
    );
    expect(resp.json['wake'], 'open');
    await c.close();
    await waiter.close();
    await l.stop();
  });

  test('request sent while the app is closed is answered on open', () async {
    final p = await pair();
    final c = await session(p);
    final answer = c.request(Op.ping, {});
    await Future<void>.delayed(const Duration(milliseconds: 200));
    // The user opens the app 20 s later.
    clock = clock.add(const Duration(seconds: 20));
    final l = listenerNow();
    await l.start();
    final r = await answer;
    expect(r.json['ok'], isTrue);
    expect(r.json['wake'], 'open');
    await c.close();
    await l.stop();
  });

  test('a cached request is handled once, across app restarts', () async {
    final p = await pair();
    final c = await session(p);
    final created = c.createEntry({
      'type': 'password',
      'label': 'GitHub',
    }, body: b('hunter2'));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final l = listenerNow();
    await l.start();
    final e = await created;
    expect(e.json['entry_id'], isA<String>());
    await c.close();
    await l.stop();
    expect(
      rig.ui.confirms.where((x) => x.action != PromptAction.pair),
      isEmpty,
    );
    final prompts = rig.vault.prompts.length;
    // The app is opened again: the same cached messages are offered again
    // by the relay and skipped.
    final l2 = listenerNow();
    await l2.start();
    await l2.wake();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(rig.vault.prompts.length, prompts);
    await l2.stop();
  });

  test('a request older than the computer waits is ignored', () async {
    final p = await pair();
    final c = await session(p);
    final answer = c.request(Op.ping, {});
    await Future<void>.delayed(const Duration(milliseconds: 100));
    clock = clock.add(const Duration(minutes: 3));
    final l = listenerNow();
    await l.start();
    await expectLater(
      answer.timeout(const Duration(milliseconds: 800)),
      throwsA(anything),
    );
    await l.stop();
    await c.close();
  });

  test('relay without catch-up: nothing cached reaches a late phone', () async {
    final p = await pair();
    final c = RpmClient.deferred(
      await relayConnect(relay, outTopic: p.h2k, inTopic: p.k2h),
      hostKey: hk,
      keeperPub: rig.keeperKey.pub,
      timeout: const Duration(seconds: 1),
    );
    final answer = c.request(Op.ping, {});
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final l = listenerNow();
    await l.start();
    await expectLater(answer, throwsA(isA<HandshakeTimeout>()));
    await l.stop();
    await c.close();
  });

  test('ntfy wire: Cache header and since', () async {
    final server = await FakeNtfyServer.start();
    final r = NtfyRelay(server.url);
    await r.publish('rpm-aaaaaaaaaaaaaaaaaaaaaaaaaa', 'kept', cache: true);
    await r.publish('rpm-aaaaaaaaaaaaaaaaaaaaaaaaaa', 'not kept');
    final sub = r.subscribe(['rpm-aaaaaaaaaaaaaaaaaaaaaaaaaa'], since: 'all');
    final e = await sub.events.first;
    expect(e.body, 'kept');
    expect(e.id, isNotNull);
    expect(e.time, isNotNull);
    await sub.close();
    r.close();
    await server.close();
    expect(utf8.encode('x'), isNotEmpty);
  });
}
