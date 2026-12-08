import 'dart:convert';
import 'dart:typed_data';

import 'package:rpm_core/rpm_core.dart';
import 'package:test/test.dart';

import 'support.dart';

Matcher rpmErr(String code) =>
    throwsA(isA<RpmError>().having((e) => e.code, 'code', code));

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
  r.ui.codeSource = () => r.keeper.debugLastCode;
  // Phrase set up at onboarding (set directly so it is not in the audit log
  // these tests check).
  r.phrase = RecoveryPhrase.generate();
  r.keeper.state.recoveryPub = (await r.phrase.keyPair()).pk;
  return r;
}

void main() {
  group('audit', () {
    test('records pairing, requests, denials and unknown hosts with registry labels', () async {
      final log = <AuditEvent>[];
      final r = await _rig(log: log);
      final (_, c) = await r.pairNewHost('lap');
      final m = await c.createEntry({
        'type': 'password',
        'label': 'Bank',
      }, body: b('pw'));
      final id = m.json['entry_id'] as String;
      await c.revealEntry({
        'entry_id': id,
        'reason': 'lying note',
      }, body: m.body);
      r.approve = false;
      await expectLater(
        c.revealEntry({'entry_id': id}, body: m.body),
        rpmErr(ErrorCode.denied),
      );
      r.approve = true;
      await c.request(Op.ping, {});
      await r.keeper
          .handle(
            RpmMessage({'op': 'x', 'id': 1}),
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
        RpmClient.pair(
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
        final m = await c.createEntry({
          'type': 'password',
          'label': 'A',
        }, body: b('pw'));
        r.approve = false;
        for (var i = 0; i < 3; i++) {
          await expectLater(
            c.revealEntry({'entry_id': m.json['entry_id']}, body: m.body),
            rpmErr(ErrorCode.denied),
          );
        }
        r.approve = true;
        final prompts = r.vault.prompts.length;
        await expectLater(
          c.revealEntry({'entry_id': m.json['entry_id']}, body: m.body),
          rpmErr(ErrorCode.rateLimited),
        );
        expect(
          r.vault.prompts.length,
          prompts,
          reason: 'locked out hosts cause no prompt',
        );
        expect(r.keeper.lockoutFor(hk.pub), isNotNull);
        r.clock.advance(const Duration(minutes: 5, seconds: 1));
        await c.revealEntry({'entry_id': m.json['entry_id']}, body: m.body);

        r.approve = false;
        for (var i = 0; i < 3; i++) {
          await expectLater(
            c.revealEntry({'entry_id': m.json['entry_id']}, body: m.body),
            rpmErr(ErrorCode.denied),
          );
        }
        r.keeper.clearLockouts();
        r.approve = true;
        await c.revealEntry({'entry_id': m.json['entry_id']}, body: m.body);
      },
    );

    test('default: no lockout, 100 prompts a minute', () async {
      final r = await _rig();
      final (hk, c) = await r.pairNewHost();
      final m = await c.createEntry({
        'type': 'password',
        'label': 'A',
      }, body: b('pw'));
      final req = {'entry_id': m.json['entry_id']};
      r.approve = false;
      for (var i = 0; i < 20; i++) {
        await expectLater(
          c.revealEntry(req, body: m.body),
          rpmErr(ErrorCode.denied),
        );
      }
      expect(r.keeper.lockoutFor(hk.pub), isNull);
      r.approve = true;
      for (var i = 0; i < 79; i++) {
        await c.revealEntry(req, body: m.body);
      }
      await expectLater(
        c.revealEntry(req, body: m.body),
        rpmErr(ErrorCode.rateLimited),
        reason: '1 add + 20 + 79 = 100 allowed, the 101st is not',
      );
    });

    test('an approval resets the denial count', () async {
      final r = await _rig(limits: const KeeperLimits(denialsBeforeLockout: 2));
      final (_, c) = await r.pairNewHost();
      final m = await c.createEntry({
        'type': 'password',
        'label': 'A',
      }, body: b('pw'));
      final req = {'entry_id': m.json['entry_id']};
      r.approve = false;
      await expectLater(
        c.revealEntry(req, body: m.body),
        rpmErr(ErrorCode.denied),
      );
      r.approve = true;
      await c.revealEntry(req, body: m.body);
      r.approve = false;
      await expectLater(
        c.revealEntry(req, body: m.body),
        rpmErr(ErrorCode.denied),
      );
      r.approve = true;
      await c.revealEntry(req, body: m.body); // not locked
    });

    test('per-host prompts per minute; other hosts unaffected', () async {
      final r = await _rig(
        limits: const KeeperLimits(promptsPerHostPerMinute: 3),
      );
      final (_, c1) = await r.pairNewHost('h1');
      final (_, c2) = await r.pairNewHost('h2');
      final m = await c1.createEntry({
        'type': 'password',
        'label': 'A',
      }, body: b('pw'));
      final req = {'entry_id': m.json['entry_id']};
      await c1.revealEntry(req, body: m.body);
      await c1.revealEntry(req, body: m.body);
      await expectLater(
        c1.revealEntry(req, body: m.body),
        rpmErr(ErrorCode.rateLimited),
      );
      await c2.revealEntry(req, body: m.body);
      r.clock.advance(const Duration(seconds: 61));
      await c1.revealEntry(req, body: m.body);
    });
  });

  group('typed code', () {
    test('add types the code; viewing only shows it on the phone', () async {
      final r = await _rig();
      final (_, c) = await r.pairNewHost();
      expect(r.ui.codePrompts, isEmpty, reason: 'pairing: the QR proves it');
      final hostCodes = <String>[];
      final m = await c.createEntry(
        {'type': 'password', 'label': 'A'},
        body: b('pw'),
        onMatchCode: hostCodes.add,
      );
      expect(hostCodes.single, matches(RegExp(r'^\d{4}$')));
      expect(r.ui.codePrompts.single.$1.action, PromptAction.create);
      final seen = <String>{};
      for (var i = 0; i < 10; i++) {
        await c.revealEntry(
          {'entry_id': m.json['entry_id']},
          body: m.body,
          onMatchCode: hostCodes.add,
        );
        // Owner's decision: no typing to view; the fingerprint prompt
        // carries the code to compare.
        expect(r.vault.prompts.last.subtitle, contains(hostCodes.last));
        seen.add(hostCodes.last);
      }
      expect(r.ui.codePrompts, hasLength(1), reason: 'still only the add');
      expect(seen.length, greaterThan(5));
    });

    test(
      'an injected view request shows a different code on the phone',
      () async {
        final r = await _rig();
        final (hk, c1) = await r.pairNewHost();
        final m = await c1.createEntry({
          'type': 'password',
          'label': 'A',
        }, body: b('pw'));
        String? onScreen;
        await c1.revealEntry(
          {'entry_id': m.json['entry_id']},
          body: m.body,
          onMatchCode: (x) => onScreen = x,
        );
        final evil = await r.session(hk);
        r.approve = false; // the user sees the mismatch and cancels
        await expectLater(
          evil.revealEntry({'entry_id': m.json['entry_id']}, body: m.body),
          throwsA(isA<RpmError>().having((e) => e.code, 'c', ErrorCode.denied)),
        );
        expect(r.vault.prompts.last.code, isNot(onScreen));
      },
    );

    test('an injected delete cannot reuse the code on screen', () async {
      final r = await _rig();
      final (hk, c1) = await r.pairNewHost();
      final m = await c1.createEntry({
        'type': 'password',
        'label': 'A',
      }, body: b('pw'));
      final onScreen = r.keeper.debugLastCode;
      final evil = await r.session(hk);
      r.ui.codeAnswer = (_, _) => onScreen;
      await expectLater(
        evil.request(Op.delete, {'entry_id': m.json['entry_id']}),
        throwsA(isA<RpmError>().having((e) => e.code, 'c', ErrorCode.denied)),
      );
      expect(r.keeper.state.entries, hasLength(1));
      expect(r.ui.codePrompts.map((p) => p.$2).toList().sublist(1), [1, 2, 3]);
    });

    test('wrong then right works; cancel denies; misses are logged', () async {
      final log = <AuditEvent>[];
      final r = await _rig(log: log);
      final (_, c) = await r.pairNewHost();
      Future<RpmMessage> add() =>
          c.createEntry({'type': 'note', 'label': 'n'}, body: b('x'));
      r.ui.codeAnswer = (_, a) => a == 1 ? '0000x' : r.keeper.debugLastCode;
      await add();
      r.ui.codeAnswer = (_, _) => null;
      await expectLater(
        add(),
        throwsA(isA<RpmError>().having((e) => e.code, 'c', ErrorCode.denied)),
      );
      r.ui.codeAnswer = (_, _) => 'nope';
      await expectLater(
        add(),
        throwsA(isA<RpmError>().having((e) => e.code, 'c', ErrorCode.denied)),
      );
      expect(
        log.map((e) => '${e.action}:${e.outcome}'),
        contains('code:wrong'),
      );
    });

    test('a host-sent code field changes nothing', () async {
      final r = await _rig();
      final (_, c) = await r.pairNewHost();
      String? real;
      await c.createEntry(
        {'type': 'password', 'label': 'A', 'code': '1234', '_match': '12'},
        body: b('pw'),
        onMatchCode: (x) => real = x,
      );
      expect(real, r.keeper.debugLastCode);
    });
  });
}
