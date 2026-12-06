import 'dart:convert';
import 'dart:typed_data';

import 'package:rps_core/rps_core.dart';
import 'package:test/test.dart';

import 'support.dart';

Matcher rpsErr(String code) =>
    throwsA(isA<RpsError>().having((e) => e.code, 'code', code));

Future<Rig> _rig({
  KeeperLimits limits = const KeeperLimits(),
  List<AuditEvent>? log,
}) async {
  final r = Rig();
  r.keeperKey = await NoiseKeyPair.generate();
  r.vault = SoftwareVault(approve: (_) async => r.approve);
  r.keeper = Keeper(
    name: 'Pixel',
    staticKey: r.keeperKey,
    vault: r.vault,
    ui: r.ui,
    now: r.clock.call,
    limits: limits,
    onAudit: log?.add,
  );
  return r;
}

void main() {
  group('recovery', () {
    test(
      'new blobs carry a wrap the offline key opens without the phone',
      () async {
        final r = await _rig();
        final (_, c) = await r.pairNewHost();
        final before = await c.request(Op.create, {
          'type': 'password',
          'label': 'old',
        }, body: b('old-pw'));
        expect(before.json['recovery'], isFalse);

        final rk = await HpkeKeyPair.generate();
        await r.keeper.setRecoveryKey(rk.pk);
        final ping = await c.request(Op.ping, {});
        expect(ping.json['recovery'], await recoveryFingerprint(rk.pk));

        final made = await c.request(Op.create, {
          'type': 'password',
          'label': 'new',
        }, body: b('new-pw'));
        expect(made.json['recovery'], isTrue);
        final prompts = r.vault.prompts.length;
        expect(utf8.decode(await recoverBlob(made.body, rk)), 'new-pw');
        expect(
          r.vault.prompts.length,
          prompts,
          reason: 'recovery needs no phone',
        );

        // Old blob was not wrapped.
        await expectLater(
          recoverBlob(before.body, rk),
          throwsA(isA<RecoveryException>()),
        );
        // Wrong key.
        final other = await HpkeKeyPair.generate();
        await expectLater(
          recoverBlob(made.body, other),
          throwsA(isA<RecoveryException>()),
        );
        // Normal path still works.
        final back = await c.request(Op.reveal, {
          'entry_id': made.json['entry_id'],
        }, body: made.body);
        expect(utf8.decode(back.body), 'new-pw');
      },
    );

    test('recovery wrap cannot be transplanted into another blob', () async {
      final r = await _rig();
      final (_, c) = await r.pairNewHost();
      final rk = await HpkeKeyPair.generate();
      await r.keeper.setRecoveryKey(rk.pk);
      final a = await c.request(Op.create, {
        'type': 'password',
        'label': 'a',
      }, body: b('A'));
      final bb = await c.request(Op.create, {
        'type': 'password',
        'label': 'b',
      }, body: b('B'));
      final (ha, _) = parseBlobHeader(a.body);
      final (hb, _) = parseBlobHeader(bb.body);
      expect(ha.recoveryWrap!.length, hb.recoveryWrap!.length);
      // Splice A's wrap into B's header bytes.
      final off = 4 + 1 + 16 + 1 + 4 + 2 + hb.wrappedDek.length + 2;
      final spliced = Uint8List.fromList(bb.body)
        ..setRange(off, off + ha.recoveryWrap!.length, ha.recoveryWrap!);
      await expectLater(
        recoverBlob(spliced, rk),
        throwsA(isA<RecoveryException>()),
      );
    });

    test(
      'state roundtrip keeps the recovery key; disable stops wrapping',
      () async {
        final r = await _rig();
        final rk = await HpkeKeyPair.generate();
        await r.keeper.setRecoveryKey(rk.pk);
        final s = KeeperState.fromJson(
          jsonDecode(jsonEncode(r.keeper.state.toJson()))
              as Map<String, dynamic>,
        );
        expect(s.recoveryPub, rk.pk);
        await r.keeper.setRecoveryKey(null);
        final (_, c) = await r.pairNewHost();
        final m = await c.request(Op.create, {
          'type': 'note',
          'label': 'n',
        }, body: b('x'));
        expect(m.json['recovery'], isFalse);
      },
    );
  });

  group('audit', () {
    test('records pairing, requests, denials and unknown hosts with registry labels', () async {
      final log = <AuditEvent>[];
      final r = await _rig(log: log);
      final (_, c) = await r.pairNewHost('lap');
      final m = await c.request(Op.create, {
        'type': 'password',
        'label': 'Bank',
      }, body: b('pw'));
      final id = m.json['entry_id'] as String;
      await c.request(Op.reveal, {
        'entry_id': id,
        'reason': 'lying note',
      }, body: m.body);
      r.approve = false;
      await expectLater(
        c.request(Op.reveal, {'entry_id': id}, body: m.body),
        rpsErr(ErrorCode.denied),
      );
      r.approve = true;
      await c.request(Op.ping, {});
      await r.keeper
          .handle(
            RpsMessage({'op': 'x', 'id': 1}),
            r.keeper.state.hosts.values.single,
          )
          .catchError((_) => okResponse(1));
      final stranger = await NoiseKeyPair.generate();
      await expectLater(r.session(stranger), throwsA(anything));
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final summary = [
        for (final e in log) '${e.action}:${e.outcome}:${e.label ?? ''}',
      ];
      expect(summary, [
        'pair:approved:',
        'create:approved:Bank',
        'reveal:approved:Bank',
        'reveal:denied:Bank',
        'connect:rejected_unknown_host:',
      ]);
      expect(log[1].entryId, id);
      expect(log[2].host, 'lap');
      expect(log.last.hostKey, hexEncode(stranger.pub).substring(0, 16));
      // No plaintext or host note in the log.
      final dump = jsonEncode([for (final e in log) e.toJson()]);
      expect(dump, isNot(contains('pw"')));
      expect(dump, isNot(contains('lying note')));
    });

    test('bad psk pairing attempt is logged', () async {
      final log = <AuditEvent>[];
      final r = await _rig(log: log);
      r.keeper.startPairing(address: 'x:1');
      final hk = await NoiseKeyPair.generate();
      await expectLater(
        RpsClient.pair(
          r.connect(),
          hostKey: hk,
          keeperPub: r.keeperKey.pub,
          psk: Uint8List(32),
          hostName: 'evil',
        ),
        throwsA(anything),
      );
      for (var i = 0; i < 100 && log.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(log.single.action, 'pair');
      expect(log.single.outcome, 'bad_psk');
    });

    test(
      'hash chain verifies, detects edits and deletions, survives rotation',
      () async {
        final l = AuditLog(maxRecords: 5);
        for (var i = 0; i < 8; i++) {
          await l.append(
            AuditEvent(
              time: DateTime.utc(2026, 1, 1, 0, i),
              action: 'reveal',
              outcome: 'approved',
              label: 'e$i',
            ),
          );
        }
        expect(l.records.length, 5);
        expect(await AuditLog.verify(l.records), isTrue);
        final reloaded = AuditLog.fromJsonl(l.toJsonl());
        expect(await AuditLog.verify(reloaded.records), isTrue);
        expect(reloaded.head, l.head);

        final edited = l.toJsonl().replaceFirst('"l":"e5"', '"l":"zz"');
        expect(
          await AuditLog.verify(AuditLog.fromJsonl(edited).records),
          isFalse,
        );
        final lines = l.toJsonl().split('\n')..removeAt(2);
        expect(
          await AuditLog.verify(AuditLog.fromJsonl(lines.join('\n')).records),
          isFalse,
        );
      },
    );
  });

  group('limits', () {
    test(
      'lockout after consecutive denials, lifted by time or by the user',
      () async {
        final r = await _rig(
          limits: const KeeperLimits(
            denialsBeforeLockout: 3,
            lockout: Duration(minutes: 5),
          ),
        );
        final (hk, c) = await r.pairNewHost();
        final m = await c.request(Op.create, {
          'type': 'password',
          'label': 'A',
        }, body: b('pw'));
        r.approve = false;
        for (var i = 0; i < 3; i++) {
          await expectLater(
            c.request(Op.reveal, {
              'entry_id': m.json['entry_id'],
            }, body: m.body),
            rpsErr(ErrorCode.denied),
          );
        }
        r.approve = true;
        final prompts = r.vault.prompts.length;
        await expectLater(
          c.request(Op.reveal, {'entry_id': m.json['entry_id']}, body: m.body),
          rpsErr(ErrorCode.rateLimited),
        );
        expect(
          r.vault.prompts.length,
          prompts,
          reason: 'locked out hosts cause no prompt',
        );
        expect(r.keeper.lockoutFor(hk.pub), isNotNull);
        r.clock.advance(const Duration(minutes: 5, seconds: 1));
        await c.request(Op.reveal, {
          'entry_id': m.json['entry_id'],
        }, body: m.body);

        r.approve = false;
        for (var i = 0; i < 3; i++) {
          await expectLater(
            c.request(Op.reveal, {
              'entry_id': m.json['entry_id'],
            }, body: m.body),
            rpsErr(ErrorCode.denied),
          );
        }
        r.keeper.clearLockouts();
        r.approve = true;
        await c.request(Op.reveal, {
          'entry_id': m.json['entry_id'],
        }, body: m.body);
      },
    );

    test('an approval resets the denial count', () async {
      final r = await _rig(limits: const KeeperLimits(denialsBeforeLockout: 2));
      final (_, c) = await r.pairNewHost();
      final m = await c.request(Op.create, {
        'type': 'password',
        'label': 'A',
      }, body: b('pw'));
      final req = {'entry_id': m.json['entry_id']};
      r.approve = false;
      await expectLater(
        c.request(Op.reveal, req, body: m.body),
        rpsErr(ErrorCode.denied),
      );
      r.approve = true;
      await c.request(Op.reveal, req, body: m.body);
      r.approve = false;
      await expectLater(
        c.request(Op.reveal, req, body: m.body),
        rpsErr(ErrorCode.denied),
      );
      r.approve = true;
      await c.request(Op.reveal, req, body: m.body); // not locked
    });

    test('per-host prompts per minute; other hosts unaffected', () async {
      final r = await _rig(
        limits: const KeeperLimits(promptsPerHostPerMinute: 3),
      );
      final (_, c1) = await r.pairNewHost('h1');
      final (_, c2) = await r.pairNewHost('h2');
      final m = await c1.request(Op.create, {
        'type': 'password',
        'label': 'A',
      }, body: b('pw'));
      final req = {'entry_id': m.json['entry_id']};
      await c1.request(Op.reveal, req, body: m.body);
      await c1.request(Op.reveal, req, body: m.body);
      await expectLater(
        c1.request(Op.reveal, req, body: m.body),
        rpsErr(ErrorCode.rateLimited),
      );
      await c2.request(Op.reveal, req, body: m.body);
      r.clock.advance(const Duration(seconds: 61));
      await c1.request(Op.reveal, req, body: m.body);
    });
  });

  group('number matching', () {
    test(
      'host and phone derive the same code per request; codes vary',
      () async {
        final r = await _rig();
        final hostCodes = <String>[];
        final hk = await NoiseKeyPair.generate();
        final offer = r.keeper.startPairing(address: 'x:1');
        final (c, _) = await RpsClient.pair(
          r.connect(),
          hostKey: hk,
          keeperPub: r.keeperKey.pub,
          psk: offer.psk,
          hostName: 'lap',
          onMatchCode: hostCodes.add,
        );
        expect(r.ui.confirms.single.matchCode, hostCodes.single);
        final m = await c.request(
          Op.create,
          {'type': 'password', 'label': 'A'},
          body: b('pw'),
          onMatchCode: hostCodes.add,
        );
        expect(r.vault.prompts.last.matchCode, hostCodes.last);
        final seen = <String>{};
        for (var i = 0; i < 8; i++) {
          await c.request(
            Op.reveal,
            {'entry_id': m.json['entry_id']},
            body: m.body,
            onMatchCode: hostCodes.add,
          );
          expect(r.vault.prompts.last.matchCode, hostCodes.last);
          expect(
            r.vault.prompts.last.subtitle,
            contains('code ${hostCodes.last}'),
          );
          seen.add(hostCodes.last);
        }
        expect(seen.length, greaterThan(1));
      },
    );

    test(
      'a second channel (injected request) gets a different binding',
      () async {
        final r = await _rig(
          limits: const KeeperLimits(promptsPerHostPerMinute: 100),
        );
        final (hk, c1) = await r.pairNewHost();
        final c2 = await r.session(hk);
        final m = await c1.request(Op.create, {
          'type': 'password',
          'label': 'A',
        }, body: b('pw'));
        var differ = 0;
        for (var i = 0; i < 10; i++) {
          String? a, bb;
          await c1.request(
            Op.reveal,
            {'entry_id': m.json['entry_id']},
            body: m.body,
            onMatchCode: (x) => a = x,
          );
          await c2.request(
            Op.reveal,
            {'entry_id': m.json['entry_id']},
            body: m.body,
            onMatchCode: (x) => bb = x,
          );
          if (a != bb) differ++;
        }
        expect(differ, greaterThan(5));
      },
    );

    test('host cannot set the code itself', () async {
      final r = await _rig();
      final (_, c) = await r.pairNewHost();
      String? real;
      await c.request(
        Op.create,
        {'type': 'password', 'label': 'A', '_match': 'xx'},
        body: b('pw'),
        onMatchCode: (x) => real = x,
      );
      expect(r.vault.prompts.last.matchCode, real);
    });
  });
}
