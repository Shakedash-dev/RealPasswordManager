@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rpm_core/rpm_core.dart';
import 'package:rpm_desktop/controller.dart';
import 'package:rpm_host/rpm_host.dart';

import 'rig.dart';

void main() {
  late Rig rig;
  late DesktopController c;

  setUp(() async {
    rig = await Rig.start();
    c = rig.controller();
    c.refresh();
  });
  tearDown(() => rig.stop());

  Future<IndexEntry> add(
    String label,
    String secret, {
    SecretType type = SecretType.password,
    bool phoneOnly = false,
  }) async {
    final e = await c.add(
      label: label,
      type: type,
      secret: bytes(secret),
      phoneOnly: phoneOnly,
    );
    expect(e, isNotNull, reason: c.error);
    return e!;
  }

  test('pair, ping, then add / reveal / totp / delete', () async {
    expect(c.paired, isFalse);
    await rig.pair(c);
    expect(c.paired, isTrue);
    expect(c.phone!.name, 'Pixel');
    expect(rig.keeper.state.hosts.values.single.name, 'laptop');

    await c.ping();
    expect(c.reachable, isTrue);
    expect(c.status!.recovery, isNotNull);

    // Match codes reach the UI while the phone is asked.
    final codes = <String>[];
    c.addListener(() {
      final code = c.pending?.code;
      if (code != null && !codes.contains(code)) codes.add(code);
    });
    final gh = await add('GitHub', 'gh-pw');
    expect(rig.ui.picked.last, codes.last);
    expect(c.entries.map((e) => e.label), ['GitHub']);
    expect(c.covered(gh), isTrue);
    expect(c.uncovered, 0);
    expect(c.pending, isNull);

    final r = await c.reveal(gh);
    expect(utf8.decode(r!.plaintext!), 'gh-pw');
    expect(rig.ui.picked.last, codes.last);

    // Phone only: never decrypted here.
    final bank = await add('Bank', 'bank-pw', phoneOnly: true);
    final rb = await c.reveal(bank);
    expect(rb!.shownOnPhone, isTrue);
    expect(rb.plaintext, isNull);
    expect(rig.ui.shown.last, 'bank-pw');

    const seed = 'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ';
    final aws = await add('AWS', seed, type: SecretType.totp);
    final t = await c.totp(aws);
    final params = TotpParams.parse(seed);
    final now = DateTime.now();
    final valid = {
      for (final d in [-30, 0, 30])
        (await totpAt(params, now.add(Duration(seconds: d)))).code,
    };
    expect(valid, contains(t!.code));

    expect(await c.delete(bank), isTrue);
    expect(c.entries.map((e) => e.label), ['AWS', 'GitHub']);
  });

  test('phone denies: readable error, nothing saved, not busy', () async {
    await rig.pair(c);
    rig.approve = false;
    final e = await c.add(
      label: 'X',
      type: SecretType.password,
      secret: bytes('x'),
    );
    expect(e, isNull);
    expect(c.error, isNotNull);
    expect(c.error, isNot(contains('Exception')));
    expect(c.entries, isEmpty);
    expect(c.busy, isFalse);
  });

  test(
    'backup marks the store up to date; restore on a new computer',
    () async {
      await rig.pair(c);
      await add('GitHub', 'gh-pw');
      expect(c.backupStale, isTrue);
      final path = '${rig.tmp.path}/b.rpmbackup';
      expect(c.backup(path), 1);
      expect(c.backupStale, isFalse);
      if (!Platform.isWindows) {
        final args = Platform.isMacOS
            ? ['-f', '%Lp', path]
            : ['-c', '%a', path];
        expect((Process.runSync('stat', args).stdout as String).trim(), '600');
      }
      // Overwriting an existing backup works too.
      expect(c.backup(path), 1);

      // Phone AND computer lost: phrase on a new phone, backup on a new
      // computer, then move the secrets.
      await rig.newPhone('Pixel 2', restoring: true);
      final c2 = rig.controller('home2');
      expect(c2.restoreBackup(path), 1);
      expect(c2.entries.single.label, 'GitHub');
      expect(c2.paired, isFalse);
      await rig.pair(c2);
      final moved = await c2.restore();
      expect(moved, isNotNull, reason: c2.error);
      expect(moved!.values.single, RestoreOutcome.restored);
      rig.keeper.endRestore();
      final r = await c2.reveal(c2.entries.single);
      expect(utf8.decode(r!.plaintext!), 'gh-pw');
    },
  );

  test('bad backup file: error, store untouched', () async {
    final f = File('${rig.tmp.path}/junk')..writeAsStringSync('not json');
    expect(c.restoreBackup(f.path), isNull);
    expect(c.error, isNotNull);
    expect(c.entries, isEmpty);
  });
}
