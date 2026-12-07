import 'dart:async';
import 'dart:typed_data';

import 'package:rps_core/rps_core.dart';
import 'package:rps_keeper/keeper_controller.dart';

/// What the CLI does for `rps pair`, with [phoneScans] standing in for the
/// phone reading the QR. Returns a ready client plus what the host stores.
class HostSide {
  final Relay relay;
  final NoiseKeyPair key;
  late String h2k, k2h;
  late Uint8List keeperPub;
  HostSide(this.relay, this.key);

  static Future<HostSide> create(Relay relay) async =>
      HostSide(relay, await NoiseKeyPair.generate());

  /// Pairs with the phone; [scan] gets the QR text the phone would read.
  Future<RpsClient> pair(
    Future<void> Function(String qr) scan, {
    String name = 'laptop',
  }) async {
    final invite = PairInvite.generate();
    final waiter = await InviteWaiter.open(relay, invite);
    try {
      final keys = StreamIterator(waiter.keeperKeys);
      unawaited(scan(invite.toQr()));
      if (!await keys.moveNext().timeout(const Duration(seconds: 10))) {
        throw StateError('no keeper');
      }
      keeperPub = keys.current;
      h2k = randomRelayTopic();
      k2h = randomRelayTopic();
      final (c, _) = await RpsClient.pair(
        await relayConnect(
          relay,
          outTopic: waiter.outTopic,
          inTopic: waiter.inTopic,
        ),
        hostKey: key,
        keeperPub: keeperPub,
        psk: await invite.psk(),
        hostName: name,
        helloExtra: {
          'relay': {'h2k': h2k, 'k2h': k2h},
        },
      );
      // The keeper drops the pairing topics once paired, as `rps pair` does:
      // later requests use the host's own topics.
      await c.close();
    } finally {
      await waiter.close();
    }
    return connect();
  }

  Future<RpsClient> connect() async => RpsClient.connect(
    await relayConnect(relay, outTopic: h2k, inTopic: k2h),
    hostKey: key,
    keeperPub: keeperPub,
  );
}

/// Pairs [c] with a fresh host over [relay].
Future<(HostSide, RpsClient)> pairController(
  KeeperController c,
  Relay relay, {
  String name = 'laptop',
}) async {
  final h = await HostSide.create(relay);
  final cl = await h.pair(c.pairWithCode, name: name);
  return (h, cl);
}
