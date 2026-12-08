import 'dart:convert';
import 'dart:typed_data';

import 'package:rpm_core/rpm_core.dart';
import 'package:test/test.dart';

import 'support.dart';

const _seed = 'otpauth://totp/Ex:a?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ';

/// An entry as the phone made them before the recovery phrase existed: no
/// recovery wrap in the blob.
Future<(String, Uint8List)> legacyEntry(
  Rig r,
  String label,
  String secret, {
  SecretType type = SecretType.password,
}) async {
  final rec = EntryRecord(
    id: Uint8List.fromList(List.generate(16, (i) => label.hashCode + i)),
    label: label,
    type: type,
    policy: Policy.defaultFor(type),
    created: DateTime.utc(2026),
    createdBy: 'legacy',
  );
  await r.vault.createKey(rec.alias, AuthLevel.biometric);
  final dek = Uint8List.fromList(List.generate(32, (i) => i * 3));
  final wrapped = await r.vault.seal(
    rec.alias,
    dek,
    BlobHeader.wrapAad(rec.id),
    const Prompt(action: PromptAction.create, label: 'x', hostName: 'h'),
  );
  r.keeper.state.entries[rec.idHex] = rec;
  final blob = await sealBlob(
    entryId: rec.id,
    type: type,
    wrappedDek: wrapped,
    dek: dek,
    plaintext: b(secret),
  );
  return (rec.idHex, blob);
}

Uint8List header(Uint8List blob) {
  final (_, n) = parseBlobHeader(blob);
  return Uint8List.sublistView(blob, 0, n);
}

void main() {
  test('no entry can be created before the phrase is set up', () async {
    final r = await Rig.create(withPhrase: false);
    final (_, c) = await r.pairNewHost();
    await expectLater(
      c.createEntry({'type': 'password', 'label': 'A'}, body: b('pw')),
      throwsA(
        isA<RpmError>()
            .having((e) => e.code, 'code', ErrorCode.policy)
            .having((e) => e.message, 'msg', contains('recovery phrase')),
      ),
    );
    expect(r.keeper.state.entries, isEmpty);
    expect(r.vault.prompts, isEmpty, reason: 'refused before any prompt');
  });

  test(
    'every new blob is wrapped to the phrase; only the phrase opens it',
    () async {
      final r = await Rig.create();
      final (_, c) = await r.pairNewHost();
      final ping = await c.request(Op.ping, {});
      final key = await r.phrase.keyPair();
      expect(ping.json['recovery_pub'], hexEncode(key.pk));
      final m = await c.createEntry({
        'type': 'password',
        'label': 'A',
      }, body: b('pw'));
      expect(m.json['recovery'], isTrue);
      expect(utf8.decode(await recoverBlob(m.body, key)), 'pw');
      await expectLater(
        recoverBlob(m.body, await RecoveryPhrase.generate().keyPair()),
        throwsA(isA<RecoveryException>()),
      );
    },
  );

  test('the phrase cannot be removed or swapped for another', () async {
    final r = await Rig.create();
    final key = await r.phrase.keyPair();
    await r.keeper.setRecoveryKey(key.pk); // same key: fine
    await expectLater(
      r.keeper.setRecoveryKey((await RecoveryPhrase.generate().keyPair()).pk),
      throwsStateError,
    );
    final s = KeeperState.fromJson(
      jsonDecode(jsonEncode(r.keeper.state.toJson())) as Map<String, dynamic>,
    );
    expect(s.recoveryPub, key.pk);
  });

  test(
    'add_recovery covers an older entry without giving out the DEK',
    () async {
      final r = await Rig.create();
      final (_, c) = await r.pairNewHost();
      final key = await r.phrase.keyPair();
      for (final (label, secret, type) in [
        ('old-pw', 'hunter2', SecretType.password),
        ('old-totp', _seed, SecretType.totp),
      ]) {
        final (id, blob) = await legacyEntry(r, label, secret, type: type);
        await expectLater(recoverBlob(blob, key), throwsA(anything));
        final w = await c.request(Op.addRecovery, {
          'entry_id': id,
        }, body: header(blob));
        expect(r.vault.prompts.last.action, PromptAction.addRecovery);
        // The answer is an HPKE wrap (not 32 raw bytes) that only the phrase
        // opens, and the DEK it holds opens the blob.
        expect(w.body.length, greaterThan(32));
        final dek = await hpkeOpen(
          key,
          recoveryInfo,
          recoveryAad(hexDecode(id), type, Policy.defaultFor(type).release),
          w.body,
        );
        expect(utf8.decode(await openBlob(blob, dek)), secret);
      }
    },
  );

  group('restore onto a new phone', () {
    late Rig oldPhone;
    late Rig newPhone;
    late RpmClient c;
    final made = <(String, Uint8List, String, String, String?)>[];

    setUp(() async {
      made.clear();
      oldPhone = await Rig.create();
      final (_, oc) = await oldPhone.pairNewHost();
      for (final (label, secret, type, release) in [
        ('GitHub', 'hunter2', 'password', null),
        ('AWS', _seed, 'totp', null),
        ('Wallet', 'abandon art', 'seed_phrase', 'phone_only'),
      ]) {
        final m = await oc.createEntry({
          'type': type,
          'label': label,
          'release': ?release,
        }, body: b(secret));
        made.add((m.json['entry_id'] as String, m.body, label, type, release));
      }
      // Old phone lost. New phone, same phrase typed in; computer re-pairs.
      newPhone = await Rig.create(withPhrase: false);
      (_, c) = await newPhone.pairNewHost();
    });

    Future<RpmMessage> restoreOne(
      (String, Uint8List, String, String, String?) e,
    ) {
      final (id, blob, label, type, release) = e;
      final (h, _) = parseBlobHeader(blob);
      return c.request(Op.restore, {
        'entry_id': id,
        'label': label,
        'type': type,
        'release': ?release,
      }, body: h.recoveryWrap!);
    }

    test('only after the phrase is typed on the phone', () async {
      await expectLater(
        restoreOne(made[0]),
        throwsA(isA<RpmError>().having((e) => e.code, 'c', ErrorCode.policy)),
      );
    });

    test(
      're-keys every entry; the computer\'s blobs stay as they are',
      () async {
        final typed = await RecoveryPhrase.parse(
          (await oldPhone.phrase.words()).join(' '),
        );
        await newPhone.keeper.beginRestore(await typed.keyPair());
        expect(newPhone.keeper.restoring, isTrue);
        for (final e in made) {
          await restoreOne(e);
        }
        expect(newPhone.vault.prompts.map((p) => p.action).toSet(), {
          PromptAction.restore,
        });
        expect(newPhone.vault.prompts.map((p) => p.label), [
          'GitHub',
          'AWS',
          'Wallet (phone only)',
        ]);
        newPhone.keeper.endRestore();
        expect(newPhone.keeper.restoring, isFalse);

        // The unchanged blobs now open through the new phone.
        final (gid, gblob, _, _, _) = made[0];
        final r = await c.revealEntry({'entry_id': gid}, body: gblob);
        expect(utf8.decode(r.body), 'hunter2');
        final (tid, tblob, _, _, _) = made[1];
        final t = await c.request(Op.totp, {'entry_id': tid}, body: tblob);
        expect(t.json['code'], matches(RegExp(r'^\d{6}$')));
        await expectLater(
          c.request(Op.unwrap, {'entry_id': tid}, body: header(tblob)),
          throwsA(isA<RpmError>().having((e) => e.code, 'c', ErrorCode.policy)),
          reason: 'TOTP seed still never leaves the phone',
        );
        final (wid, wblob, _, _, _) = made[2];
        final w = await c.revealEntry({'entry_id': wid}, body: wblob);
        expect(w.json['shown_on_phone'], isTrue);
        expect(newPhone.ui.shown.single.$2, 'abandon art');
        // New entries keep going to the same phrase.
        final n = await c.createEntry({
          'type': 'note',
          'label': 'new',
        }, body: b('x'));
        expect(
          utf8.decode(
            await recoverBlob(n.body, await oldPhone.phrase.keyPair()),
          ),
          'x',
        );
        // Survives a restart of the app (wrapped DEK kept in phone state).
        final state = KeeperState.fromJson(
          jsonDecode(jsonEncode(newPhone.keeper.state.toJson()))
              as Map<String, dynamic>,
        );
        final again = await Rig.create(state: state, vault: newPhone.vault);
        final host = state.hosts.values.single;
        final u = await again.keeper.handle(
          RpmMessage({
            'op': Op.unwrap,
            'id': 1,
            'entry_id': gid,
          }, header(gblob)),
          host,
        );
        expect(utf8.decode(await openBlob(gblob, u.body)), 'hunter2');
      },
    );

    test('a computer cannot change type or release at restore time', () async {
      final typed = await RecoveryPhrase.parse(
        (await oldPhone.phrase.words()).join(' '),
      );
      await newPhone.keeper.beginRestore(await typed.keyPair());
      final (aid, ablob, _, _, _) = made[1]; // TOTP
      final (wid, wblob, _, _, _) = made[2]; // seed phrase, phone only
      final lies = [
        (aid, ablob, 'AWS', 'note', null), // TOTP seed as a note
        (aid, ablob, 'AWS', 'password', null),
        (wid, wblob, 'Wallet', 'note', null),
      ];
      for (final e in lies) {
        await expectLater(
          restoreOne(e),
          throwsA(
            isA<RpmError>().having((x) => x.code, 'c', ErrorCode.mismatch),
          ),
          reason: '${e.$3} as ${e.$4} ${e.$5}',
        );
      }
      expect(newPhone.keeper.state.entries, isEmpty);
      expect(newPhone.vault.prompts, isEmpty, reason: 'refused before');
      // The truth still works.
      await restoreOne(made[1]);
      await restoreOne(made[2]);
      expect(newPhone.keeper.state.entries, hasLength(2));
    });

    test(
      'a wrap from before the binding still restores, as phone-only',
      () async {
        final key = await oldPhone.phrase.keyPair();
        final id = Uint8List.fromList(List.generate(16, (i) => i + 1));
        final dek = Uint8List.fromList(List.generate(32, (i) => 255 - i));
        final wrap = await hpkeSeal(
          key.pk,
          recoveryInfo,
          legacyRecoveryAad(id),
          dek,
        );
        final blob = await sealBlob(
          entryId: id,
          type: SecretType.password,
          wrappedDek: Uint8List(60),
          dek: dek,
          plaintext: b('old secret'),
          recoveryWrap: wrap,
        );
        // Offline recovery opens it.
        expect(utf8.decode(await recoverBlob(blob, key)), 'old secret');
        // Restore takes it, but nothing of it can go to a computer any more.
        await newPhone.keeper.beginRestore(key);
        await c.request(Op.restore, {
          'entry_id': hexEncode(id),
          'label': 'Old',
          'type': 'password',
        }, body: wrap);
        final e = newPhone.keeper.state.entries[hexEncode(id)]!;
        expect(e.policy.release, Release.phoneOnly);
        expect(newPhone.vault.prompts.single.label, 'Old (phone only)');
      },
    );

    test(
      'wrong phrase, duplicates and an expired session are refused',
      () async {
        await newPhone.keeper.beginRestore(
          await RecoveryPhrase.generate().keyPair(),
        );
        await expectLater(
          restoreOne(made[0]),
          throwsA(
            isA<RpmError>().having((e) => e.code, 'c', ErrorCode.mismatch),
          ),
        );
        expect(newPhone.keeper.state.entries, isEmpty);
      },
    );

    test('duplicate and expiry', () async {
      await newPhone.keeper.beginRestore(await oldPhone.phrase.keyPair());
      await restoreOne(made[0]);
      await expectLater(
        restoreOne(made[0]),
        throwsA(isA<RpmError>().having((e) => e.message, 'm', 'exists')),
      );
      newPhone.clock.t = newPhone.clock.t.add(Keeper.restoreWindow);
      expect(newPhone.keeper.restoring, isFalse);
      await expectLater(
        restoreOne(made[1]),
        throwsA(isA<RpmError>().having((e) => e.code, 'c', ErrorCode.policy)),
      );
    });

    test('restore is not slowed by the per-minute host limit', () async {
      await newPhone.keeper.beginRestore(await oldPhone.phrase.keyPair());
      // Make 12 more entries on the old phone (limit is 10 prompts/min).
      final (_, oc) = await oldPhone.pairNewHost('more');
      for (var i = 0; i < 12; i++) {
        // Spread out on the OLD phone, which does apply the limit.
        oldPhone.clock.t = oldPhone.clock.t.add(const Duration(seconds: 10));
        final m = await oc.createEntry({
          'type': 'note',
          'label': 'n$i',
        }, body: b('$i'));
        made.add((m.json['entry_id'] as String, m.body, 'n$i', 'note', null));
      }
      for (final e in made) {
        await restoreOne(e);
      }
      expect(newPhone.keeper.state.entries, hasLength(made.length));
    });
  });
}
