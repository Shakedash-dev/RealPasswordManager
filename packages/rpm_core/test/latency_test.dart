// Counts relay round trips per operation with a latency model of the relay
// (SlowRelay). ntfy.sh cannot be reached from CI, so these are modelled
// numbers: they show how many sequential relay trips an operation needs.
import 'dart:typed_data';

import 'package:rpm_core/rpm_core.dart';
import 'package:test/test.dart';

import 'relay_test.dart' show relayPair;
import 'support.dart';

const rtt = Duration(milliseconds: 100);

void main() {
  late Rig r;
  late MemoryRelay net;
  late RelayKeeperListener listener;
  late NoiseKeyPair hk;
  late ({String h2k, String k2h, Uint8List keeperPub}) p;
  late RpmMessage entry;

  setUp(() async {
    r = await Rig.create();
    net = MemoryRelay(maxBody: 1 << 20);
    final phoneRelay = SlowRelay(net, rtt: rtt);
    await phoneRelay.warm(); // the phone has been running for a while
    listener = RelayKeeperListener(phoneRelay, r.keeper);
    await listener.start();
    hk = await NoiseKeyPair.generate();
    final invite = PairInvite.generate();
    p = await relayPair(
      net,
      invite,
      hk,
      phoneScans: () => listener.openInvite(invite),
    );
    final c = await RpmClient.connect(
      await relayConnect(net, outTopic: p.h2k, inTopic: p.k2h),
      hostKey: hk,
      keeperPub: p.keeperPub,
    );
    entry = await c.createEntry({
      'type': 'password',
      'label': 'A',
    }, body: b('x'));
    await c.close();
  });
  tearDown(() => listener.stop());

  /// One CLI-style operation: a cold relay connection, one session.
  Future<double> op(String name, Future<void> Function(RpmClient) f) async {
    final relay = SlowRelay(net, rtt: rtt);
    final sw = Stopwatch()..start();
    final c = RpmClient.deferred(
      await relayConnect(relay, outTopic: p.h2k, inTopic: p.k2h),
      hostKey: hk,
      keeperPub: p.keeperPub,
      now: r.clock.call,
    );
    await f(c);
    // The answer is in; closing the session happens off the critical path.
    final t = sw.elapsedMilliseconds / rtt.inMilliseconds;
    await c.close();
    // ignore: avoid_print
    print(
      '$name: ${t.toStringAsFixed(1)} round trips '
      '(${relay.publishes} publishes, ${relay.subscribes} subscribe)',
    );
    return t;
  }

  test('desktop: relay connection kept open between operations', () async {
    final relay = SlowRelay(net, rtt: rtt);
    final d = RelayDialer(relay, outTopic: p.h2k, inTopic: p.k2h);
    Future<double> one(Future<void> Function(RpmClient) f) async {
      final sw = Stopwatch()..start();
      final c = RpmClient.deferred(
        await d.connect(),
        hostKey: hk,
        keeperPub: p.keeperPub,
        now: r.clock.call,
      );
      await f(c);
      final t = sw.elapsedMilliseconds / rtt.inMilliseconds;
      await c.close();
      return t;
    }

    final first = await one((c) => c.request(Op.ping, {}));
    final later = await one(
      (c) =>
          c.revealEntry({'entry_id': entry.json['entry_id']}, body: entry.body),
    );
    // ignore: avoid_print
    print(
      'desktop: first ${first.toStringAsFixed(1)}, '
      'then unlock ${later.toStringAsFixed(1)} round trips',
    );
    expect(later, lessThan(3.0));
    expect(relay.subscribes, 1);
    await d.close();
  });

  test('round trips per operation (cold computer, warm phone)', () async {
    expect(await op('ping', (c) => c.request(Op.ping, {})), lessThan(6));
    await op(
      'unlock',
      (c) =>
          c.revealEntry({'entry_id': entry.json['entry_id']}, body: entry.body),
    );
  });
}
