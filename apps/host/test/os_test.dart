// OS integrations that differ per platform: the keyring that holds the
// computer key, and the clipboard. Each group runs on its own OS in CI.
@Timeout(Duration(minutes: 2))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:rpm_host/src/sinks.dart';
import 'package:rpm_host/src/store.dart';
import 'package:test/test.dart';

String _rand() => List.generate(
  8,
  (_) => Random.secure().nextInt(16).toRadixString(16),
).join();

void main() {
  late Directory tmp;
  setUp(() async => tmp = await Directory.systemTemp.createTemp('rpm_os'));
  tearDown(() => tmp.delete(recursive: true));

  test('detect picks the OS keyring', () {
    final s = KeyStash.detect(tmp);
    if (Platform.isMacOS) expect(s, isA<MacKeychainStash>());
    if (Platform.isWindows) expect(s, isA<DpapiStash>());
  });

  test('default store folder', () {
    final env = Map.of(Platform.environment)
      ..remove('RPM_HOME')
      ..remove('XDG_DATA_HOME');
    final d = HostStore.defaultDir(env).path;
    if (Platform.isWindows) {
      expect(d, '${Platform.environment['LOCALAPPDATA']}\\RPM');
    } else {
      expect(d, endsWith('/.local/share/rpm'));
    }
  });

  group('macOS keychain', () {
    late MacKeychainStash k;
    final id = 'test-${_rand()}';
    setUp(() => k = MacKeychainStash(service: 'RPM-test'));
    tearDown(() => k.remove(id));

    test('save, load, replace', () async {
      expect(await k.load(id), isNull);
      expect(await k.save(id, 'aa' * 32), isTrue);
      expect(await k.load(id), 'aa' * 32);
      expect(await k.save(id, 'bb' * 32), isTrue);
      expect(await k.load(id), 'bb' * 32);
      expect(await k.load('$id-other'), isNull);
    });

    test('computer key lives in the keychain, not in host.json', () async {
      final s = HostStore(tmp, stash: k);
      final (kp, _) = await s.hostIdentity(defaultName: 'mac');
      final j = File('${tmp.path}/host.json').readAsStringSync();
      expect(j, isNot(contains('priv')));
      expect(s.keyLocation, 'keyring:macos-keychain');
      final again = HostStore(tmp, stash: k);
      final (kp2, _) = await again.hostIdentity();
      expect(kp2.pub, kp.pub);
      final kid = (jsonDecode(j) as Map)['key_id'] as String;
      k.remove(kid);
    });
  }, testOn: 'mac-os');

  group('Windows DPAPI', () {
    test('save, load, and a copy with a changed byte fails', () async {
      final f = File('${tmp.path}\\host.key');
      final k = DpapiStash(f);
      expect(await k.save('id1', 'cc' * 32), isTrue);
      expect(await k.save('id2', 'dd' * 32), isTrue);
      expect(await DpapiStash(f).load('id1'), 'cc' * 32);
      expect(await DpapiStash(f).load('id2'), 'dd' * 32);
      expect(f.readAsStringSync(), isNot(contains('cc' * 32)));
      // The id is part of the entropy: a sealed value moved to another id
      // does not open.
      final m = (jsonDecode(f.readAsStringSync()) as Map)
          .cast<String, dynamic>();
      f.writeAsStringSync(jsonEncode({'id1': m['id2']}));
      expect(await k.load('id1'), isNull);
      f.writeAsStringSync(
        jsonEncode({'id1': base64Encode(List.filled(64, 1))}),
      );
      expect(await k.load('id1'), isNull);
    });

    test('computer key sealed by DPAPI, not in host.json', () async {
      final s = HostStore.fromEnv({
        ...Platform.environment,
        'RPM_HOME': tmp.path,
      });
      expect(s.stash, isA<DpapiStash>());
      final (kp, _) = await s.hostIdentity(defaultName: 'win');
      expect(
        File('${tmp.path}\\host.json').readAsStringSync(),
        isNot(contains('priv')),
      );
      expect(s.keyLocation, 'keyring:windows-dpapi');
      final again = HostStore.fromEnv({
        ...Platform.environment,
        'RPM_HOME': tmp.path,
      });
      expect((await again.hostIdentity()).$1.pub, kp.pub);
    });
  }, testOn: 'windows');

  group('clipboard', () {
    test('copy, read back, clear only our own value', () async {
      final v = Uint8List.fromList(utf8.encode('pä\$s+^%~(){}[]"\'w0rd'));
      await setClipboard(v);
      expect(await readClipboard(), v);
      await clearClipboardIf(Uint8List.fromList(utf8.encode('other')));
      expect(await readClipboard(), v, reason: 'not ours: left alone');
      await clearClipboardIf(v);
      expect(await readClipboard(), isEmpty);
    });
  }, testOn: 'windows || mac-os');

  test('macOS typing script escapes quotes and backslashes', () {
    expect(
      utf8.decode(macTypeScript(r'a"b\c')),
      'tell application "System Events" to keystroke "a\\"b\\\\c"\n',
    );
  });
}
