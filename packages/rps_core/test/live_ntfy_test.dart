@Tags(['live'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:rps_core/io.dart';
import 'package:rps_core/rps_core.dart';
import 'package:test/test.dart';

import 'support.dart';

/// Against the real public relay. Opt in: RPS_LIVE_RELAY=1 dart test -t live
void main() {
  final on = Platform.environment['RPS_LIVE_RELAY'] == '1';
  test(
    'pair + reveal over https://ntfy.sh',
    () async {
      final relay = NtfyRelay(defaultRelay);
      final rig = await Rig.create();
      final listener = RelayKeeperListener(relay, rig.keeper);
      await listener.start();
      final hk = await NoiseKeyPair.generate();
      final invite = PairInvite.generate();
      final sw = Stopwatch()..start();
      final waiter = await InviteWaiter.open(relay, invite);
      await listener.openInvite(invite);
      final pub = await waiter.keeperKeys.first.timeout(
        const Duration(seconds: 20),
      );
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
        hostName: 'live-test',
        helloExtra: {
          'relay': {'h2k': h2k, 'k2h': k2h},
        },
      );
      await pc.close();
      await waiter.close();
      print('paired in ${sw.elapsedMilliseconds} ms');
      sw.reset();
      final c = await RpsClient.connect(
        await relayConnect(relay, outTopic: h2k, inTopic: k2h),
        hostKey: hk,
        keeperPub: pub,
      );
      final created = await c.request(Op.create, {
        'type': 'password',
        'label': 'L',
      }, body: b('live-pw'));
      final r = await c.request(Op.reveal, {
        'entry_id': created.json['entry_id'],
        'mode': 'host',
      }, body: created.body);
      await c.close();
      print('create + reveal in ${sw.elapsedMilliseconds} ms');
      expect(utf8.decode(r.body), 'live-pw');
      await listener.stop();
      relay.close();
    },
    skip: on ? false : 'set RPS_LIVE_RELAY=1 to hit the public relay',
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
