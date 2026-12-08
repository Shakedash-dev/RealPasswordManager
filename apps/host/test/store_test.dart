@TestOn('linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:rpm_core/rpm_core.dart';
import 'package:rpm_host/src/store.dart';
import 'package:test/test.dart';

/// A stand-in for `secret-tool` that keeps secrets in a folder. No Secret
/// Service runs in CI, so the real keyring is NOT exercised here.
Future<String> fakeSecretTool(Directory d) async {
  final vault = Directory('${d.path}/vault')..createSync();
  final exe = File('${d.path}/secret-tool');
  await exe.writeAsString('''#!/bin/sh
cmd="\$1"; shift
[ "\$1" = "--label=RPM computer key" ] && shift
id="\$4"
case "\$cmd" in
  store) cat > "${vault.path}/\$id" ;;
  lookup) [ -f "${vault.path}/\$id" ] && cat "${vault.path}/\$id" || exit 1 ;;
  *) exit 2 ;;
esac
''');
  await Process.run('chmod', ['+x', exe.path]);
  return exe.path;
}

void main() {
  late Directory tmp;
  setUp(() async => tmp = await Directory.systemTemp.createTemp('store'));
  tearDown(() => tmp.delete(recursive: true));

  Map<String, dynamic> hostJson(Directory home) =>
      jsonDecode(File('${home.path}/host.json').readAsStringSync())
          as Map<String, dynamic>;

  test('with a keyring the folder holds no private key', () async {
    final exe = await fakeSecretTool(tmp);
    final home = Directory('${tmp.path}/home');
    final s = HostStore(home, stash: SecretToolStash(exe: exe));
    final (kp, name) = await s.hostIdentity(defaultName: 'lap');
    expect(name, 'lap');
    final j = hostJson(home);
    expect(j.containsKey('priv'), isFalse);
    expect(j['keyring'], 'secret-service');
    expect(s.keyLocation, 'keyring:secret-service');
    for (final f in home.listSync(recursive: true).whereType<File>()) {
      expect(
        f.readAsStringSync(),
        isNot(contains(hexEncode(kp.priv))),
        reason: f.path,
      );
    }
    // A fresh process finds the same key.
    final again = HostStore(home, stash: SecretToolStash(exe: exe));
    expect((await again.hostIdentity()).$1.pub, kp.pub);
    await again.setHostName('renamed');
    expect(
      (await HostStore(
        home,
        stash: SecretToolStash(exe: exe),
      ).hostIdentity()).$2,
      'renamed',
    );

    // The copied folder alone: no key.
    final copy = HostStore(home);
    await expectLater(copy.hostIdentity(), throwsA(isA<StoreException>()));
  });

  test('an older host.json is moved into the keyring', () async {
    final home = Directory('${tmp.path}/home');
    final old = HostStore(home);
    final (kp, _) = await old.hostIdentity(defaultName: 'lap');
    expect(hostJson(home)['priv'], hexEncode(kp.priv));
    final exe = await fakeSecretTool(tmp);
    final s = HostStore(home, stash: SecretToolStash(exe: exe));
    expect((await s.hostIdentity()).$1.pub, kp.pub);
    expect(hostJson(home).containsKey('priv'), isFalse);
  });

  test('keyring present but refusing (locked, no service): file', () async {
    final home = Directory('${tmp.path}/home');
    final s = HostStore(home, stash: SecretToolStash(exe: '/bin/false'));
    final (kp, _) = await s.hostIdentity(defaultName: 'lap');
    expect(hostJson(home)['priv'], hexEncode(kp.priv));
    expect(s.keyLocation, 'file');
  });

  test('keyring unreadable later: a clear error, not a new key', () async {
    final exe = await fakeSecretTool(tmp);
    final home = Directory('${tmp.path}/home');
    await HostStore(home, stash: SecretToolStash(exe: exe)).hostIdentity();
    Directory('${tmp.path}/vault').deleteSync(recursive: true);
    await expectLater(
      HostStore(home, stash: SecretToolStash(exe: exe)).hostIdentity(),
      throwsA(
        isA<StoreException>().having((e) => '$e', 'msg', contains('unlocked')),
      ),
    );
  });
}
