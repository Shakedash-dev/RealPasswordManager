import 'dart:convert';

import 'package:rpm_core/rpm_core.dart';
import 'package:test/test.dart';

import 'support.dart';

final _cloned = throwsA(
  isA<RpmError>().having((e) => e.code, 'code', ErrorCode.cloned),
);

void main() {
  group('copied computer files (session ratchet)', () {
    late Rig r;
    late NoiseKeyPair hk;
    late MemoryTokens real;
    late Map<String, dynamic> req;
    late RpmMessage m;

    setUp(() async {
      r = await Rig.create();
      final (k, c) = await r.pairNewHost();
      hk = k;
      real = r.tokens[hexEncode(hk.pub)]!;
      expect(real.value, isNotNull, reason: 'pairing hands out the first');
      m = await c.createEntry({
        'type': 'password',
        'label': 'A',
      }, body: b('pw'));
      req = {'entry_id': m.json['entry_id']};
      await c.close();
    });

    Future<void> use(MemoryTokens t) async {
      final c = await r.session(hk, tokens: t);
      try {
        await c.request(Op.ping, {});
      } finally {
        await c.close();
      }
    }

    test('each session moves the token on; the computer keeps up', () async {
      final seen = {real.value};
      for (var i = 0; i < 4; i++) {
        await use(real);
        seen.add(real.value);
      }
      expect(seen, hasLength(5));
      expect(r.keeper.state.hosts.values.single.cloned, isFalse);
    });

    test('copy two sessions behind: refused, host blocked', () async {
      await use(real);
      final copy = MemoryTokens(real.value); // files copied now
      await use(real);
      await use(real);
      await expectLater(use(copy), _cloned);
      final h = r.keeper.state.hosts.values.single;
      expect(h.cloned, isTrue);
      // Both copies are the same key; the real one is blocked too.
      await expectLater(use(real), _cloned);
      // Survives a restart of the app.
      final s = KeeperState.fromJson(
        jsonDecode(jsonEncode(r.keeper.state.toJson())) as Map<String, dynamic>,
      );
      expect(s.hosts.values.single.cloned, isTrue);
    });

    // Re-presenting the current token must work (a reply lost on the relay
    // would otherwise lock out the real computer), so a copy and the real
    // computer can each get through once after they split. Whichever falls
    // behind next is caught, and that blocks both.
    for (final copyFirst in [true, false]) {
      test('copy and real taking turns: caught within two rounds '
          '(copy first: $copyFirst)', () async {
        await use(real);
        final copy = MemoryTokens(real.value);
        final order = copyFirst ? [copy, real] : [real, copy];
        var ok = 0;
        Object? err;
        for (var i = 0; i < 4 && err == null; i++) {
          try {
            await use(order[i % 2]);
            ok++;
          } on RpmError catch (e) {
            err = e;
          }
        }
        expect((err as RpmError?)?.code, ErrorCode.cloned);
        expect(ok, lessThanOrEqualTo(3));
        await expectLater(use(real), _cloned);
        await expectLater(use(copy), _cloned);
      });
    }

    test(
      'a session with no token after the ratchet started is a copy',
      () async {
        await use(real);
        await expectLater(use(MemoryTokens()), _cloned);
      },
    );

    test('lost answer: presenting the current token again is fine', () async {
      await use(real);
      final before = real.value;
      // The phone answered but the computer never saved the new token.
      final c = await r.session(hk, tokens: MemoryTokens(before));
      await c.request(Op.ping, {});
      await c.close();
      expect(real.value, before);
      await use(real);
      await use(real);
      expect(r.keeper.state.hosts.values.single.cloned, isFalse);
    });

    test('app and CLI racing on one computer is not a copy', () async {
      await use(real);
      for (var i = 0; i < 3; i++) {
        final a = await r.session(hk);
        final c = await r.session(hk);
        await Future.wait([a.request(Op.ping, {}), c.request(Op.ping, {})]);
        await a.close();
        await c.close();
        await use(real);
      }
      expect(r.keeper.state.hosts.values.single.cloned, isFalse);
    });

    test(
      'blocked host shows in the audit log and is refused before prompts',
      () async {
        final log = <AuditEvent>[];
        final k = Keeper(
          name: 'Pixel',
          staticKey: r.keeperKey,
          vault: r.vault,
          ui: r.ui,
          state: r.keeper.state,
          onAudit: log.add,
        );
        r.ui.codeSource = () => k.debugLastCode;
        final copy = MemoryTokens('00' * 16);
        final (h, kk) = pipe();
        final serving = k.serve(kk);
        final c = await RpmClient.connect(
          h,
          hostKey: hk,
          keeperPub: r.keeperKey.pub,
          tokens: copy,
        );
        final prompts = r.vault.prompts.length;
        await expectLater(c.revealEntry(req, body: m.body), _cloned);
        await serving;
        expect(r.vault.prompts.length, prompts);
        expect(log.map((e) => '${e.action}:${e.outcome}'), ['clone:suspected']);
      },
    );
  });

  test('a lockout (when turned on) survives restarting the app', () async {
    const limits = KeeperLimits(denialsBeforeLockout: 3);
    final r = await Rig.create(limits: limits);
    final (hk, c) = await r.pairNewHost();
    final m = await c.createEntry({
      'type': 'password',
      'label': 'A',
    }, body: b('pw'));
    r.approve = false;
    for (var i = 0; i < 3; i++) {
      await expectLater(
        c.revealEntry({'entry_id': m.json['entry_id']}, body: m.body),
        throwsA(isA<RpmError>()),
      );
    }
    expect(r.keeper.lockoutFor(hk.pub), isNotNull);
    final saved = jsonEncode(r.keeper.state.toJson());
    final again = await Rig.create(
      state: KeeperState.fromJson(jsonDecode(saved) as Map<String, dynamic>),
      vault: r.vault,
      limits: limits,
    );
    again.clock.t = r.clock.t;
    expect(again.keeper.lockoutFor(hk.pub), isNotNull);
    final before = again.persisted;
    await again.keeper.clearLockouts();
    expect(again.keeper.lockoutFor(hk.pub), isNull);
    expect(again.persisted, greaterThan(before));
  });
}
