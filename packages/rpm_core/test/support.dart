import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:rpm_core/rpm_core.dart';

Uint8List b(String s) => Uint8List.fromList(utf8.encode(s));

class TestUi implements KeeperUi {
  bool confirmAnswer = true;

  /// Where the "user" reads the number from (the computer's screen). Set by
  /// [Rig]. [codeAnswer] overrides it (null result = cancel).
  String? Function()? codeSource;
  String? Function(Prompt p, List<String> choices)? codeAnswer;
  final codePrompts = <(Prompt, List<String>)>[];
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

  @override
  Future<String?> pickCode(Prompt p, List<String> choices) async {
    codePrompts.add((p, choices));
    final a = codeAnswer;
    return a != null ? a(p, choices) : codeSource?.call();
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
    KeeperLimits limits = const KeeperLimits(),
    bool wakesOnOpen = false,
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
      limits: limits,
      onStateChanged: (_) async => r.persisted++,
      wakesOnOpen: wakesOnOpen,
    );
    r.ui.codeSource = () => r.keeper.debugLastCode;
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

  /// Each paired host's session tokens, by host public key (hex).
  final tokens = <String, MemoryTokens>{};

  Future<(NoiseKeyPair, RpmClient)> pairNewHost([
    String name = 'laptop',
  ]) async {
    final hk = await NoiseKeyPair.generate();
    final offer = keeper.startPairing(address: '127.0.0.1:1');
    final t = tokens[hexEncode(hk.pub)] = MemoryTokens();
    final (c, _) = await RpmClient.pair(
      connect(),
      hostKey: hk,
      keeperPub: keeperKey.pub,
      psk: offer.psk,
      hostName: name,
      tokens: t,
    );
    return (hk, c);
  }

  /// A new session. [tokens] defaults to the host's own (a copy of the
  /// computer's files would bring its own).
  Future<RpmClient> session(NoiseKeyPair hk, {SessionTokens? tokens}) =>
      RpmClient.connect(
        connect(),
        hostKey: hk,
        keeperPub: keeperKey.pub,
        tokens: tokens ?? this.tokens[hexEncode(hk.pub)],
      );
}
