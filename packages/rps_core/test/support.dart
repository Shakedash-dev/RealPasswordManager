import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:rps_core/rps_core.dart';

Uint8List b(String s) => Uint8List.fromList(utf8.encode(s));

class TestUi implements KeeperUi {
  bool confirmAnswer = true;
  final confirms = <Prompt>[];
  final shown = <(Prompt, String)>[];

  @override
  Future<bool> confirm(Prompt p) async {
    confirms.add(p);
    return confirmAnswer;
  }

  @override
  Future<void> showSecret(Prompt p, Uint8List plaintext) async {
    shown.add((p, utf8.decode(plaintext)));
  }
}

class Clock {
  DateTime t = DateTime.utc(2026, 1, 1, 12);
  DateTime call() => t;
  void advance(Duration d) => t = t.add(d);
}

/// In-memory duplex pipe: returns (hostSide, keeperSide).
(FramedConnection, FramedConnection) pipe() {
  final h2k = StreamController<List<int>>();
  final k2h = StreamController<List<int>>();
  final host = FramedConnection(
    k2h.stream,
    h2k.add,
    close: () async {
      await h2k.close();
    },
  );
  final keeper = FramedConnection(
    h2k.stream,
    k2h.add,
    close: () async {
      await k2h.close();
    },
  );
  return (host, keeper);
}

class Rig {
  final clock = Clock();
  final ui = TestUi();
  bool approve = true;
  late final SoftwareVault vault;
  late final Keeper keeper;
  late final NoiseKeyPair keeperKey;
  int persisted = 0;

  /// The phone's recovery phrase, set up as onboarding would.
  late final RecoveryPhrase phrase;

  static Future<Rig> create({
    KeeperState? state,
    SoftwareVault? vault,
    bool withPhrase = true,
  }) async {
    final r = Rig();
    r.keeperKey = await NoiseKeyPair.generate();
    r.vault = vault ?? SoftwareVault(approve: (_) async => r.approve);
    r.keeper = Keeper(
      name: 'Pixel',
      staticKey: r.keeperKey,
      vault: r.vault,
      ui: r.ui,
      state: state,
      now: r.clock.call,
      onStateChanged: (_) async => r.persisted++,
    );
    r.phrase = RecoveryPhrase.generate();
    if (withPhrase && r.keeper.state.recoveryPub == null) {
      await r.keeper.setRecoveryKey((await r.phrase.keyPair()).pk);
    }
    return r;
  }

  /// Opens an in-memory connection; keeper serves the other end.
  FramedConnection connect() {
    final (h, k) = pipe();
    unawaited(keeper.serve(k));
    return h;
  }

  Future<(NoiseKeyPair, RpsClient)> pairNewHost([
    String name = 'laptop',
  ]) async {
    final hk = await NoiseKeyPair.generate();
    final offer = keeper.startPairing(address: '127.0.0.1:1');
    final (c, _) = await RpsClient.pair(
      connect(),
      hostKey: hk,
      keeperPub: keeperKey.pub,
      psk: offer.psk,
      hostName: name,
    );
    return (hk, c);
  }

  Future<RpsClient> session(NoiseKeyPair hk) =>
      RpsClient.connect(connect(), hostKey: hk, keeperPub: keeperKey.pub);
}
