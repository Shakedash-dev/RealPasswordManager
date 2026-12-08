// The first request inside the first handshake message ("early"): one relay
// trip less, without letting a recording of that message do anything.
import 'dart:async';

import 'package:rpm_core/rpm_core.dart';
import 'package:test/test.dart';

import 'support.dart';

/// A host-to-keeper pipe that records every byte the host sends.
(FramedConnection, FramedConnection, List<int>) recordingPipe() {
  final sent = <int>[];
  final h2k = StreamController<List<int>>();
  final k2h = StreamController<List<int>>();
  final host = FramedConnection(k2h.stream, (b) {
    sent.addAll(b);
    h2k.add(b);
  }, close: () async => h2k.close());
  final keeper = FramedConnection(
    h2k.stream,
    k2h.add,
    close: () async => k2h.close(),
  );
  return (host, keeper, sent);
}

/// Feeds [bytes] (a recording) to [k] as a new connection.
Future<void> replay(Keeper k, List<int> bytes) async {
  final h2k = StreamController<List<int>>();
  final k2h = StreamController<List<int>>();
  k2h.stream.listen((_) {});
  final conn = FramedConnection(
    h2k.stream,
    k2h.add,
    close: () async => k2h.close(),
  );
  final done = k.serve(conn);
  h2k.add(bytes);
  await Future<void>.delayed(const Duration(milliseconds: 50));
  await h2k.close();
  await done;
}

void main() {
  late Rig r;
  late NoiseKeyPair hk;
  late RpmMessage m;
  late Map<String, dynamic> req;

  setUp(() async {
    r = await Rig.create();
    final (k, c) = await r.pairNewHost();
    hk = k;
    m = await c.createEntry({'type': 'password', 'label': 'A'}, body: b('pw'));
    req = {'entry_id': m.json['entry_id']};
    await c.close();
  });

  RpmClient deferred(FramedConnection conn, {DateTime Function()? now}) =>
      RpmClient.deferred(
        conn,
        hostKey: hk,
        keeperPub: r.keeperKey.pub,
        tokens: r.tokens[hexEncode(hk.pub)],
        now: now ?? r.clock.call,
      );

  Future<int> publishesFor(Future<void> Function(RpmClient) f) async {
    final relay = MemoryRelay(maxBody: 1 << 20);
    final host = r.keeper.state.hosts.values.single;
    final l = RelayKeeperListener(relay, r.keeper);
    await l.start();
    try {
      final c = deferred(
        await relayConnect(
          relay,
          outTopic: host.relayIn!,
          inTopic: host.relayOut!,
        ),
      );
      final before = relay.published;
      await f(c);
      final n = relay.published - before;
      await c.close();
      return n;
    } finally {
      await l.stop();
    }
  }

  test(
    'early: one message each way for a ping, wrap stays in-session',
    () async {
      // Rig hosts have no relay topics; give this one some.
      final h = r.keeper.state.hosts.values.single;
      r.keeper.state.hosts[h.pubHex] = TrustedHost(
        pub: h.pub,
        name: h.name,
        pairedAt: h.pairedAt,
        relayIn: randomRelayTopic(),
        relayOut: randomRelayTopic(),
        token: h.token,
        pending: h.pending,
      );
      expect(
        await publishesFor((c) => c.request(Op.ping, {})),
        3,
        reason: 'msg1+ping, msg2, answer',
      );
      expect(
        await publishesFor(
          (c) => c.createEntry({'type': 'note', 'label': 'n'}, body: b('x')),
        ),
        greaterThanOrEqualTo(4),
        reason: 'msg1, msg2, wrap request, answer (+ code)',
      );
    },
  );

  test('early unlock works and asks for the code as usual', () async {
    final (h, k, _) = recordingPipe();
    unawaited(r.keeper.serve(k));
    String? code;
    final c = deferred(h);
    final out = await c.revealEntry(
      req,
      body: m.body,
      onMatchCode: (x) => code = x,
    );
    expect(out.body, b('pw'));
    expect(code, r.keeper.debugLastCode);
    await c.close();
  });

  test('a recorded first message cannot be replayed', () async {
    final (h, k, sent) = recordingPipe();
    unawaited(r.keeper.serve(k));
    final c = deferred(h);
    await c.revealEntry(req, body: m.body);
    await c.close();
    final prompts = r.vault.prompts.length;
    final codes = r.ui.codePrompts.length;
    await replay(r.keeper, sent);
    expect(r.vault.prompts.length, prompts);
    expect(r.ui.codePrompts.length, codes, reason: 'no prompt at all');
  });

  test(
    'replayed after an app restart: refused, and no false copy alarm',
    () async {
      final (h, k, sent) = recordingPipe();
      unawaited(r.keeper.serve(k));
      final c = deferred(h);
      await c.request(Op.ping, {});
      await c.close();
      // The real computer moves on; its old token goes stale.
      for (var i = 0; i < 2; i++) {
        final s = await r.session(hk);
        await s.request(Op.ping, {});
        await s.close();
      }
      // Same state, fresh process: the replay cache is empty.
      final again = Keeper(
        name: 'Pixel',
        staticKey: r.keeperKey,
        vault: r.vault,
        ui: r.ui,
        state: r.keeper.state,
        now: r.clock.call,
      );
      await replay(again, sent);
      expect(r.keeper.state.hosts.values.single.cloned, isFalse);
    },
  );

  test(
    'computer clock far off: the request goes again in the session',
    () async {
      final (h, k, _) = recordingPipe();
      unawaited(r.keeper.serve(k));
      final c = deferred(
        h,
        now: () => r.clock.t.subtract(const Duration(hours: 3)),
      );
      final out = await c.revealEntry(req, body: m.body);
      expect(out.body, b('pw'));
      expect(r.keeper.state.hosts.values.single.cloned, isFalse);
      await c.close();
    },
  );

  test('a copy using early data is still caught in the session', () async {
    final real = r.tokens[hexEncode(hk.pub)]!;
    final copy = MemoryTokens(real.value);
    for (var i = 0; i < 3; i++) {
      final s = await r.session(hk);
      await s.request(Op.ping, {});
      await s.close();
    }
    final (h, k, _) = recordingPipe();
    unawaited(r.keeper.serve(k));
    final c = RpmClient.deferred(
      h,
      hostKey: hk,
      keeperPub: r.keeperKey.pub,
      tokens: copy,
      now: r.clock.call,
    );
    await expectLater(
      c.request(Op.ping, {}),
      throwsA(isA<RpmError>().having((e) => e.code, 'c', ErrorCode.cloned)),
    );
    expect(r.keeper.state.hosts.values.single.cloned, isTrue);
  });

  test('handshake timeout is its own error (safe to retry)', () async {
    final h2k = StreamController<List<int>>();
    final k2h = StreamController<List<int>>();
    h2k.stream.listen((_) {}); // nobody answers
    final conn = FramedConnection(k2h.stream, h2k.add, close: () async {});
    final c = RpmClient.deferred(
      conn,
      hostKey: hk,
      keeperPub: r.keeperKey.pub,
      timeout: const Duration(milliseconds: 100),
    );
    await expectLater(c.request(Op.ping, {}), throwsA(isA<HandshakeTimeout>()));
  });
}
