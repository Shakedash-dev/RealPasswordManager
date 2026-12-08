import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:rpm_core/rpm_core.dart';
import 'package:test/test.dart';

import 'support.dart';

Matcher rpmErr(String code) =>
    throwsA(isA<RpmError>().having((e) => e.code, 'code', code));

const _seed =
    'otpauth://totp/Ex:alice?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&digits=8';

void main() {
  late Rig rig;
  setUp(() async => rig = await Rig.create());

  Future<(String, Uint8List)> create(
    RpmClient c,
    String label,
    String secret, {
    String type = 'password',
    String? release,
  }) async {
    final r = await c.createEntry({
      'type': type,
      'label': label,
      'release': ?release,
    }, body: b(secret));
    return (r.json['entry_id'] as String, r.body);
  }

  // Regression: on Android the platform channel returns read-only byte
  // arrays; wiping the unwrapped DEK in place threw "Cannot modify an
  // unmodifiable list" and every reveal failed with `internal error`.
  test('vault returning read-only bytes (Android channel)', () async {
    final r = await Rig.create(vault: SoftwareVault(readOnlyResults: true));
    final (_, c) = await r.pairNewHost();
    final (id, blob) = await create(c, 'GitHub', 'hunter2');
    final rev = await c.revealEntry({'entry_id': id}, body: blob);
    expect(utf8.decode(rev.body), 'hunter2');
    await c.revealEntry({'entry_id': id, 'mode': 'phone'}, body: blob);
    expect(r.ui.shown.last.$2, 'hunter2');
    final (tid, tblob) = await create(c, 'AWS', _seed, type: 'totp');
    final t = await c.request(Op.totp, {'entry_id': tid}, body: tblob);
    expect(t.json['code'], matches(RegExp(r'^\d{8}$')));
  });

  group('pairing', () {
    test('pairs, stores host, then plain IK sessions work', () async {
      final (hk, c) = await rig.pairNewHost('work-laptop');
      expect(rig.ui.confirms.single.action, PromptAction.pair);
      expect(rig.ui.confirms.single.label, 'work-laptop');
      expect(rig.keeper.state.hosts[hexEncode(hk.pub)]!.name, 'work-laptop');
      expect(rig.keeper.activeOffer, isNull, reason: 'psk is single-use');
      // Same channel is usable after pairing.
      expect((await c.request(Op.ping, {})).json['name'], 'Pixel');
      final s = await rig.session(hk);
      expect((await s.request(Op.ping, {})).json['version'], protocolVersion);
    });

    test('QR roundtrip', () async {
      final o = rig.keeper.startPairing(address: '10.0.0.5:7787');
      final q = PairingOffer.parseQr(o.toQr());
      expect(q.pub, rig.keeperKey.pub);
      expect(q.psk, o.psk);
      expect(q.addr, '10.0.0.5:7787');
      expect(() => PairingOffer.parseQr('{"v":2}'), throwsFormatException);
      expect(() => PairingOffer.parseQr('nope'), throwsFormatException);
    });

    test('wrong psk: no prompt, host not stored, offer survives', () async {
      final hk = await NoiseKeyPair.generate();
      final offer = rig.keeper.startPairing(address: 'x:1');
      await expectLater(
        RpmClient.pair(
          rig.connect(),
          hostKey: hk,
          keeperPub: rig.keeperKey.pub,
          psk: Uint8List(32),
          hostName: 'evil',
        ),
        throwsA(anything),
      );
      expect(rig.ui.confirms, isEmpty);
      expect(rig.keeper.state.hosts, isEmpty);
      expect(rig.keeper.activeOffer, same(offer));
    });

    test('offer burns after 5 failed psk attempts', () async {
      final offer = rig.keeper.startPairing(address: 'x:1');
      for (var i = 0; i < 5; i++) {
        final hk = await NoiseKeyPair.generate();
        await expectLater(
          RpmClient.pair(
            rig.connect(),
            hostKey: hk,
            keeperPub: rig.keeperKey.pub,
            psk: Uint8List(32)..[0] = i + 1,
            hostName: 'evil',
          ),
          throwsA(anything),
        );
        // Keeper notices when the client hangs up (well before its timeout).
        final sw = Stopwatch()..start();
        while (offer.failedAttempts < i + 1) {
          expect(sw.elapsed, lessThan(Duration(seconds: 2)));
          await Future<void>.delayed(Duration(milliseconds: 5));
        }
      }
      expect(rig.keeper.activeOffer, isNull);
    });

    test('expired offer rejected', () async {
      final hk = await NoiseKeyPair.generate();
      final offer = rig.keeper.startPairing(address: 'x:1');
      rig.clock.advance(pairingTtl + Duration(seconds: 1));
      await expectLater(
        RpmClient.pair(
          rig.connect(),
          hostKey: hk,
          keeperPub: rig.keeperKey.pub,
          psk: offer.psk,
          hostName: 'late',
        ),
        throwsA(isA<FramingException>()),
      );
      expect(rig.keeper.state.hosts, isEmpty);
    });

    test('psk cannot be reused by a second host', () async {
      final offer = rig.keeper.startPairing(address: 'x:1');
      final h1 = await NoiseKeyPair.generate();
      await RpmClient.pair(
        rig.connect(),
        hostKey: h1,
        keeperPub: rig.keeperKey.pub,
        psk: offer.psk,
        hostName: 'a',
      );
      final h2 = await NoiseKeyPair.generate();
      await expectLater(
        RpmClient.pair(
          rig.connect(),
          hostKey: h2,
          keeperPub: rig.keeperKey.pub,
          psk: offer.psk,
          hostName: 'b',
        ),
        throwsA(anything),
      );
      expect(rig.keeper.state.hosts.length, 1);
    });

    test('declined on phone', () async {
      rig.ui.confirmAnswer = false;
      final hk = await NoiseKeyPair.generate();
      final offer = rig.keeper.startPairing(address: 'x:1');
      await expectLater(
        RpmClient.pair(
          rig.connect(),
          hostKey: hk,
          keeperPub: rig.keeperKey.pub,
          psk: offer.psk,
          hostName: 'h',
        ),
        rpmErr(ErrorCode.denied),
      );
      expect(rig.keeper.state.hosts, isEmpty);
    });

    test('no offer open: pairing attempt gets nothing', () async {
      final hk = await NoiseKeyPair.generate();
      await expectLater(
        RpmClient.pair(
          rig.connect(),
          hostKey: hk,
          keeperPub: rig.keeperKey.pub,
          psk: Uint8List(32),
          hostName: 'h',
        ),
        throwsA(isA<FramingException>()),
      );
    });

    test(
      'unknown host static is dropped before any application data',
      () async {
        final stranger = await NoiseKeyPair.generate();
        await expectLater(
          rig.session(stranger),
          throwsA(isA<FramingException>()),
        );
      },
    );

    test('revoked host is cut off mid-session', () async {
      final (hk, c) = await rig.pairNewHost();
      await c.request(Op.ping, {});
      await rig.keeper.removeHost(hk.pub);
      await expectLater(
        c.request(Op.ping, {}),
        throwsA(isA<FramingException>()),
      );
      await expectLater(rig.session(hk), throwsA(isA<FramingException>()));
    });
  });

  group('entries', () {
    late RpmClient c;
    setUp(() async => (_, c) = await rig.pairNewHost('laptop'));

    test('create + reveal password to host', () async {
      final (id, blob) = await create(c, 'GitHub', 'hunter2');
      expect(rig.vault.prompts.last.action, PromptAction.create);
      final (h, _) = parseBlobHeader(blob);
      expect(hexEncode(h.entryId), id);
      expect(h.type, SecretType.password);
      final r = await c.revealEntry({
        'entry_id': id,
        'reason': 'login',
      }, body: blob);
      expect(utf8.decode(r.body), 'hunter2');
      expect(r.json['shown_on_phone'], false);
      final p = rig.vault.prompts.last;
      expect(p.action, PromptAction.reveal);
      expect(p.label, 'GitHub');
      expect(p.hostName, 'laptop');
      expect(rig.keeper.state.entries[id]!.label, 'GitHub');
    });

    test('confused deputy: prompt label comes from registry, host text is only a note', () async {
      final (bank, bankBlob) = await create(c, 'Bank', 'b4nk');
      await c.revealEntry({
        'entry_id': bank,
        'reason': 'Reveal "Gmail" to laptop',
      }, body: bankBlob);
      final p = rig.vault.prompts.last;
      expect(p.label, 'Bank');
      expect(p.title, 'Unlock "Bank" on laptop');
      expect(p.title, isNot(contains('Gmail')));
      expect(p.subtitle, contains('host says: "Reveal "Gmail" to laptop"'));
    });

    test(
      'host name in prompt comes from pairing record, not request',
      () async {
        final (id, blob) = await create(c, 'X', 's');
        await c.revealEntry({
          'entry_id': id,
          'host': 'trusted-desktop',
          'name': 'trusted-desktop',
        }, body: blob);
        expect(rig.vault.prompts.last.hostName, 'laptop');
      },
    );

    test(
      'control characters in host note are neutralised and capped',
      () async {
        final (id, blob) = await create(c, 'X', 's');
        await c.revealEntry({
          'entry_id': id,
          'reason': 'a\nb\u0000${'z' * 500}',
        }, body: blob);
        final n = rig.vault.prompts.last.hostNote!;
        expect(n, startsWith('a b '));
        expect(n.length, 200);
      },
    );

    test(
      'blob swap: blob of A sent as entry B fails BEFORE any prompt',
      () async {
        final (a, aBlob) = await create(c, 'A', 'secret-a');
        final (bId, _) = await create(c, 'B', 'secret-b');
        final before = rig.vault.prompts.length;
        await expectLater(
          c.revealEntry({'entry_id': bId}, body: aBlob),
          rpmErr(ErrorCode.mismatch),
        );
        expect(rig.vault.prompts.length, before);
        expect(a, isNot(bId));
      },
    );

    test(
      'forged header (entry_id rewritten) fails: unwrap is bound to entry',
      () async {
        final (_, aBlob) = await create(c, 'A', 'secret-a');
        final (bId, _) = await create(c, 'B', 'secret-b');
        // Rewrite A's header to claim it is B. Passes pre-checks, must fail
        // at unwrap (different K_e + AAD) and never release A's plaintext.
        final forged = Uint8List.fromList(aBlob)
          ..setRange(5, 21, hexDecode(bId));
        await expectLater(
          c.revealEntry({'entry_id': bId}, body: forged),
          rpmErr(ErrorCode.mismatch),
        );
      },
    );

    test('type byte rewritten is rejected', () async {
      final (id, blob) = await create(c, 'A', 's');
      final t = Uint8List.fromList(blob)..[21] = SecretType.note.index;
      await expectLater(
        c.revealEntry({'entry_id': id}, body: t),
        rpmErr(ErrorCode.mismatch),
      );
    });

    test('tampered ciphertext chunk rejected after unwrap', () async {
      final (id, blob) = await create(c, 'A', 'secret');
      final t = Uint8List.fromList(blob)..[blob.length - 1] ^= 1;
      await expectLater(
        c.revealEntry({'entry_id': id}, body: t),
        rpmErr(ErrorCode.mismatch),
      );
    });

    test('tampered wrapped DEK rejected', () async {
      final (id, blob) = await create(c, 'A', 'secret');
      final (h, _) = parseBlobHeader(blob);
      // wrapped_dek starts after magic(4)+ver(1)+id(16)+type(1)+chunk(4)+len(2)
      final t = Uint8List.fromList(blob)..[28 + h.wrappedDek.length ~/ 2] ^= 1;
      await expectLater(
        c.revealEntry({'entry_id': id}, body: t),
        rpmErr(ErrorCode.mismatch),
      );
    });

    test('garbage blob and unknown entry', () async {
      final (id, _) = await create(c, 'A', 's');
      await expectLater(
        c.request(Op.unwrap, {'entry_id': id}, body: b('junk')),
        rpmErr(ErrorCode.badRequest),
      );
      await expectLater(
        c.request(Op.unwrap, {'entry_id': '11' * 16}, body: b('x')),
        rpmErr(ErrorCode.unknownEntry),
      );
      await expectLater(
        c.request(Op.unwrap, {'entry_id': 'nothex'}),
        rpmErr(ErrorCode.badRequest),
      );
      await expectLater(
        c.request('frobnicate', {}),
        rpmErr(ErrorCode.badRequest),
      );
    });

    test('user denies: no plaintext, channel still usable', () async {
      final (id, blob) = await create(c, 'A', 's');
      rig.approve = false;
      await expectLater(
        c.revealEntry({'entry_id': id}, body: blob),
        rpmErr(ErrorCode.denied),
      );
      rig.approve = true;
      expect(
        utf8.decode((await c.revealEntry({'entry_id': id}, body: blob)).body),
        's',
      );
    });

    test('denied create leaves no key and no entry', () async {
      rig.approve = false;
      await expectLater(create(c, 'A', 's'), rpmErr(ErrorCode.denied));
      expect(rig.keeper.state.entries, isEmpty);
    });

    test(
      'seed phrase defaults to phone_only: shown on phone, never sent',
      () async {
        final (id, blob) = await create(
          c,
          'Wallet',
          'abandon ability able',
          type: 'seed_phrase',
          release: 'host',
        ); // host cannot loosen
        expect(rig.keeper.state.entries[id]!.policy.release, Release.phoneOnly);
        final r = await c.revealEntry({
          'entry_id': id,
          'mode': 'host',
        }, body: blob);
        expect(r.body, isEmpty);
        expect(r.json['shown_on_phone'], true);
        expect(rig.ui.shown.single.$2, 'abandon ability able');
        expect(rig.ui.shown.single.$1.action, PromptAction.showOnPhone);
        expect(rig.vault.prompts.last.action, PromptAction.showOnPhone);
      },
    );

    test('host may request stricter policy', () async {
      final (id, blob) = await create(
        c,
        'Recovery codes',
        'x',
        type: 'note',
        release: 'phone_only',
      );
      expect(rig.keeper.state.entries[id]!.policy.release, Release.phoneOnly);
      final r = await c.revealEntry({'entry_id': id}, body: blob);
      expect(r.body, isEmpty);
    });

    test('mode phone on a host-release entry displays on phone', () async {
      final (id, blob) = await create(c, 'A', 'pw');
      final r = await c.revealEntry({
        'entry_id': id,
        'mode': 'phone',
      }, body: blob);
      expect(r.body, isEmpty);
      expect(rig.ui.shown.single.$2, 'pw');
    });

    test('TOTP: only the code leaves the phone', () async {
      final (id, blob) = await create(c, 'AWS', _seed, type: 'totp');
      rig.clock.t = DateTime.fromMillisecondsSinceEpoch(59000, isUtc: true);
      final r = await c.request(Op.totp, {'entry_id': id}, body: blob);
      expect(r.json['code'], '94287082');
      expect(r.json['valid_for'], 1);
      expect(r.body, isEmpty);
      expect(rig.vault.prompts.last.action, PromptAction.totp);
      await expectLater(
        c.revealEntry({'entry_id': id}, body: blob),
        rpmErr(ErrorCode.policy),
      );
      // Viewing the seed on the phone itself is allowed.
      await c.revealEntry({'entry_id': id, 'mode': 'phone'}, body: blob);
      expect(rig.ui.shown.single.$2, _seed);
    });

    test('TOTP on a non-totp entry and bad TOTP seeds are rejected', () async {
      final (id, blob) = await create(c, 'A', 'pw');
      await expectLater(
        c.request(Op.totp, {'entry_id': id}, body: blob),
        rpmErr(ErrorCode.badRequest),
      );
      await expectLater(
        create(c, 'T', 'not base32 !!', type: 'totp'),
        rpmErr(ErrorCode.badRequest),
      );
      expect(rig.keeper.state.entries.length, 1);
      expect(rig.vault.prompts.map((p) => p.action), [
        PromptAction.create,
      ], reason: 'bad seed caught on the host, before the phone prompts');
    });

    test('rate limit per entry', () async {
      final (id, blob) = await create(c, 'A', 'pw');
      rig.keeper.state.entries[id]!.policy = rig
          .keeper
          .state
          .entries[id]!
          .policy
          .copyWith(minIntervalSeconds: 30);
      await c.revealEntry({'entry_id': id}, body: blob);
      rig.clock.advance(Duration(seconds: 10));
      await expectLater(
        c.revealEntry({'entry_id': id}, body: blob),
        rpmErr(ErrorCode.rateLimited),
      );
      rig.clock.advance(Duration(seconds: 21));
      await c.revealEntry({'entry_id': id}, body: blob);
    });

    test('delete: confirm removes key + entry; decline keeps it', () async {
      final (id, blob) = await create(c, 'A', 'pw');
      rig.ui.confirmAnswer = false;
      await expectLater(
        c.request(Op.delete, {'entry_id': id}),
        rpmErr(ErrorCode.denied),
      );
      expect(rig.keeper.state.entries, contains(id));
      rig.ui.confirmAnswer = true;
      await c.request(Op.delete, {'entry_id': id});
      expect(rig.ui.confirms.last.label, 'A');
      expect(rig.keeper.state.entries, isEmpty);
      expect(await rig.vault.containsKey('rpm_e_$id'), isFalse);
      await expectLater(
        c.revealEntry({'entry_id': id}, body: blob),
        rpmErr(ErrorCode.unknownEntry),
      );
    });

    test('bad create requests', () async {
      for (final args in [
        {'type': 'password', 'label': ''},
        {'type': 'password', 'label': 'x' * 201},
        {'type': 'wat', 'label': 'x'},
        {'type': 'password', 'label': 'x', 'release': 'everyone'},
      ]) {
        await expectLater(
          c.createEntry(args, body: b('s')),
          rpmErr(ErrorCode.badRequest),
          reason: '$args',
        );
      }
    });

    test('file: multi-chunk blob and multi-frame transport (3 MB)', () async {
      final data = Uint8List.fromList(
        List.generate(3 * 1024 * 1024 + 17, (i) => (i * 7) & 0xff),
      );
      final r = await c.createEntry({
        'type': 'file',
        'label': 'f.bin',
      }, body: data);
      final back = await c.revealEntry({
        'entry_id': r.json['entry_id'],
      }, body: r.body);
      expect(back.body, data);
    });

    test('state persists and restores', () async {
      final (id, blob) = await create(c, 'A', 'pw');
      expect(rig.persisted, greaterThan(0));
      final json = jsonEncode(rig.keeper.state.toJson());
      final restored = KeeperState.fromJson(
        jsonDecode(json) as Map<String, dynamic>,
      );
      expect(restored.entries[id]!.label, 'A');
      expect(restored.hosts.length, 1);
      final rig2 = await Rig.create(state: restored, vault: rig.vault);
      final host = restored.hosts.values.single;
      final r = await rig2.keeper.handle(
        RpmMessage({'op': Op.unwrap, 'id': 1, 'entry_id': id}, blob),
        host,
      );
      expect(utf8.decode(await openBlob(blob, r.body)), 'pw');
    });

    test('the phone only ever handles the 32-byte key', () async {
      // wrap takes a key, never a secret.
      await expectLater(
        c.request(Op.wrap, {
          'type': 'password',
          'label': 'X',
        }, body: b('hunter2-plaintext')),
        rpmErr(ErrorCode.badRequest),
      );
      expect(rig.keeper.state.entries, isEmpty);
      // unwrap answers with the key; the blob is opened on the host.
      final (id, blob) = await create(c, 'A', 'hunter2');
      final (_, start) = parseBlobHeader(blob);
      final r = await c.request(Op.unwrap, {
        'entry_id': id,
      }, body: Uint8List.sublistView(blob, 0, start));
      expect(r.body, hasLength(32));
      expect(utf8.decode(await openBlob(blob, r.body)), 'hunter2');
      // The old plaintext ops are gone.
      await expectLater(
        c.request('create', {'type': 'password', 'label': 'Y'}, body: b('p')),
        rpmErr(ErrorCode.badRequest),
      );
    });

    test('unwrap refused for TOTP and phone-only, before any prompt', () async {
      final (tid, tblob) = await create(c, 'T', _seed, type: 'totp');
      final (pid, pblob) = await create(
        c,
        'P',
        'seed words',
        type: 'seed_phrase',
        release: 'phone_only',
      );
      final prompts = rig.vault.prompts.length;
      await expectLater(
        c.request(Op.unwrap, {'entry_id': tid}, body: tblob),
        rpmErr(ErrorCode.policy),
      );
      await expectLater(
        c.request(Op.unwrap, {'entry_id': pid}, body: pblob),
        rpmErr(ErrorCode.policy),
      );
      expect(rig.vault.prompts.length, prompts);
      // The helper falls back to showing a phone-only entry on the phone.
      final r = await c.revealEntry({'entry_id': pid}, body: pblob);
      expect(r.json['shown_on_phone'], isTrue);
      expect(r.body, isEmpty);
      expect(rig.ui.shown.single.$2, 'seed words');
    });
  });

  test('prompts from two hosts never overlap', () async {
    var active = 0, maxActive = 0;
    final gate = <Completer<void>>[];
    final r = await Rig.create(
      vault: SoftwareVault(
        approve: (_) async {
          active++;
          maxActive = active > maxActive ? active : maxActive;
          final c = Completer<void>();
          gate.add(c);
          await c.future;
          active--;
          return true;
        },
      ),
    );
    // Pair two hosts (pairing uses ui.confirm, not the vault).
    final (_, c1) = await r.pairNewHost('h1');
    final (_, c2) = await r.pairNewHost('h2');
    final f1 = c1.createEntry({'type': 'password', 'label': 'a'}, body: b('1'));
    final f2 = c2.createEntry({'type': 'password', 'label': 'b'}, body: b('2'));
    while (gate.length < 2) {
      await Future<void>.delayed(Duration(milliseconds: 5));
      for (final g in gate) {
        if (!g.isCompleted) g.complete();
      }
    }
    for (final g in gate) {
      if (!g.isCompleted) g.complete();
    }
    await Future.wait([f1, f2]);
    expect(maxActive, 1);
  });
}
