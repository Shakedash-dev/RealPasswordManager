// End-to-end: the real compiled `realpm` binary <-> an in-process keeper
// (rpm_core Keeper + SoftwareVault) through a local ntfy-compatible relay,
// using the same HTTP relay client as production.
@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:rpm_core/io.dart';
import 'package:rpm_core/rpm_core.dart';
import 'package:rpm_host/src/store.dart';
import 'package:test/test.dart';

class _Ui implements KeeperUi {
  bool confirmAnswer = true;
  final confirms = <Prompt>[];
  final shown = <String>[];
  @override
  Future<bool> confirm(Prompt p) async {
    confirms.add(p);
    return confirmAnswer;
  }

  @override
  Future<void> showSecret(Prompt p, Uint8List plaintext) async =>
      shown.add(utf8.decode(plaintext));

  /// The simulated user reads the code off the computer's screen.
  String? Function()? codeSource;
  final picked = <String>[];
  @override
  Future<String?> pickCode(Prompt p, List<String> choices) async {
    final c = codeSource?.call();
    if (c != null) picked.add(c);
    return c;
  }
}

late Directory tmp;
late String rpmExe;

/// Unix permission bits; on Windows (no such bits) the expected value, so
/// those checks pass there and the Unix runs keep them honest.
String _mode(String path, [String expected = '600']) {
  if (Platform.isWindows) return expected;
  final args = Platform.isMacOS ? ['-f', '%Lp', path] : ['-c', '%a', path];
  return (Process.runSync('stat', args).stdout as String).trim();
}

/// Environment for `realpm`: the OS keyring is left out (RPM_KEYRING=0
/// except on Linux, where a PATH without secret-tool does the same), so a
/// locked keychain cannot stop a test with a prompt.
Map<String, String> _env(Map<String, String> m, {String? extraPath}) => {
  ...m,
  'NO_COLOR': '1',
  if (Platform.isLinux)
    'PATH': [?extraPath, '/usr/bin', '/bin'].join(':')
  else
    'RPM_KEYRING': '0',
};

void _copyDir(String from, String to) {
  for (final e in Directory(from).listSync(recursive: true)) {
    final rel = e.path.substring(from.length);
    if (e is Directory) {
      Directory('$to$rel').createSync(recursive: true);
    } else if (e is File) {
      File('$to$rel').parent.createSync(recursive: true);
      e.copySync('$to$rel');
    }
  }
}

void main() {
  late Keeper keeper;
  late FakeNtfyServer relayServer;
  late NtfyRelay keeperRelay;
  late RelayKeeperListener listener;
  late SoftwareVault vault;
  late _Ui ui;
  late String home;
  late RecoveryPhrase phrase;
  var approve = true;
  String? denyLabel; // the phone denies prompts for this label

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('rpm_e2e');
    rpmExe = '${tmp.path}/rpm${Platform.isWindows ? '.exe' : ''}';
    final r = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      'bin/realpm.dart',
      '-o',
      rpmExe,
    ]);
    if (r.exitCode != 0) fail('compile failed: ${r.stdout}\n${r.stderr}');
  });
  tearDownAll(() => tmp.delete(recursive: true));

  setUp(() async {
    approve = true;
    denyLabel = null;
    ui = _Ui()..codeSource = (() => keeper.debugLastCode);
    vault = SoftwareVault(approve: (_) async => approve);
    keeper = Keeper(
      name: 'Pixel',
      staticKey: await NoiseKeyPair.generate(),
      vault: vault,
      ui: ui,
    );
    // Onboarding on the phone: phrase made and written down.
    phrase = RecoveryPhrase.generate();
    await keeper.setRecoveryKey((await phrase.keyPair()).pk);
    relayServer = await FakeNtfyServer.start();
    keeperRelay = NtfyRelay(relayServer.url);
    listener = RelayKeeperListener(keeperRelay, keeper);
    await listener.start();
    home = (await tmp.createTemp('home')).path;
  });
  tearDown(() async {
    await listener.stop();
    keeperRelay.close();
    await relayServer.close();
  });

  /// The phone going away (app killed / offline).
  Future<void> keeperDown() => listener.stop();

  /// The phone is lost: a new phone (new keys, empty registry) on the same
  /// relay. [restoreFrom]: the user typed that phrase at its first start.
  Future<void> newPhone({RecoveryPhrase? restoreFrom}) async {
    await listener.stop();
    ui = _Ui()..codeSource = (() => keeper.debugLastCode);
    vault = SoftwareVault(
      approve: (p) async => approve && p.label != denyLabel,
    );
    keeper = Keeper(
      name: 'Pixel 2',
      staticKey: await NoiseKeyPair.generate(),
      vault: vault,
      ui: ui,
    );
    if (restoreFrom != null) {
      final typed = await RecoveryPhrase.parse(
        (await restoreFrom.words()).join(' '),
      );
      await keeper.beginRestore(await typed.keyPair());
    }
    listener = RelayKeeperListener(keeperRelay, keeper);
    await listener.start();
  }

  /// The phone app is killed and started again: same Keystore and identity,
  /// state reloaded from its JSON file, nothing kept in memory.
  Future<void> restartPhone() async {
    await listener.stop();
    final saved = jsonEncode(keeper.state.toJson());
    keeper = Keeper(
      name: keeper.name,
      staticKey: keeper.staticKey,
      vault: vault,
      ui: ui,
      state: KeeperState.fromJson((jsonDecode(saved) as Map).cast()),
    );
    listener = RelayKeeperListener(keeperRelay, keeper);
    await listener.start();
  }

  Future<ProcessResult> realpm(
    List<String> args, {
    String? stdinText,
    List<int>? stdinBytes,
    String? rpmHome,
    String? extraPath,
  }) async {
    final p = await Process.start(
      rpmExe,
      args,
      environment: _env({
        'RPM_HOME': rpmHome ?? home,
        'RPM_RELAY': relayServer.url,
        'RPM_HANDSHAKE_MS': '1500',
      }, extraPath: extraPath),
    );
    if (stdinBytes != null) p.stdin.add(stdinBytes);
    if (stdinText != null) p.stdin.write(stdinText);
    await p.stdin.close();
    final out = p.stdout.fold<List<int>>([], (a, b) => a..addAll(b));
    final err = p.stderr.transform(utf8.decoder).join();
    final code = await p.exitCode;
    return ProcessResult(p.pid, code, await out, await err);
  }

  String out(ProcessResult r) => utf8.decode(r.stdout as List<int>);

  /// Runs `realpm pair`, reads the code it prints, and lets the in-process
  /// keeper "scan" it, as the phone app does.
  Future<ProcessResult> pairRun({
    String? rpmHome,
    String name = 'test-laptop',
    String? Function(String code)? scanned,
  }) async {
    final p = await Process.start(
      rpmExe,
      ['pair', '--name', name],
      environment: _env({
        'RPM_HOME': rpmHome ?? home,
        'RPM_RELAY': relayServer.url,
      }),
    );
    await p.stdin.close();
    final outBuf = StringBuffer();
    final err = p.stderr.transform(utf8.decoder).join();
    var opened = false;
    await for (final line
        in p.stdout.transform(utf8.decoder).transform(const LineSplitter())) {
      outBuf.writeln(line);
      final m = RegExp(r'code instead:\s+([A-Z2-7-]{19})').firstMatch(line);
      if (m != null && !opened) {
        opened = true;
        final code = scanned == null ? m.group(1)! : scanned(m.group(1)!);
        if (code != null) {
          await listener.openInvite(PairInvite(code, relay: relayServer.url));
        }
      }
    }
    final code = await p.exitCode;
    return ProcessResult(
      p.pid,
      code,
      utf8.encode(outBuf.toString()),
      await err,
    );
  }

  Future<void> pair({String? rpmHome}) async {
    final r = await pairRun(rpmHome: rpmHome);
    expect(r.exitCode, 0, reason: '${r.stderr}');
  }

  test('iPhone (wakes on open): realpm waits, asks to open the app, '
      'and the request is answered when it opens', () async {
    await listener.stop();
    keeper = Keeper(
      name: 'iPhone',
      staticKey: await NoiseKeyPair.generate(),
      vault: vault,
      ui: ui,
      wakesOnOpen: true,
    );
    await keeper.setRecoveryKey((await phrase.keyPair()).pk);
    var seen = <String, int>{};
    RelayKeeperListener appOpen() => RelayKeeperListener(
      keeperRelay,
      keeper,
      catchUp: RelayCatchUp(seen: seen, onChanged: (s) => seen = Map.of(s)),
    );
    listener = appOpen();
    await listener.start();
    await pair();
    final k = jsonDecode(File('$home/keeper.json').readAsStringSync());
    expect(k['wake'], 'open');
    var r = await realpm(['add', 'Bank', '--stdin'], stdinText: 'p4ss');
    expect(r.exitCode, 0, reason: '${r.stderr}');
    await keeperDown(); // the user leaves the app

    final p = await Process.start(rpmExe, [
      'get',
      'Bank',
      '--stdout',
    ], environment: _env({'RPM_HOME': home, 'RPM_RELAY': relayServer.url}));
    await p.stdin.close();
    final out = p.stdout.fold<List<int>>([], (a, b) => a..addAll(b));
    final err = StringBuffer();
    final asked = Completer<void>();
    p.stderr.transform(utf8.decoder).listen((t) {
      err.write(t);
      if (t.contains('Open RPM on iPhone') && !asked.isCompleted) {
        asked.complete();
      }
    });
    await asked.future.timeout(const Duration(seconds: 20));
    await Future<void>.delayed(const Duration(seconds: 2));
    listener = appOpen(); // the user opens the app
    await listener.start();
    expect(await p.exitCode, 0, reason: '$err');
    expect(utf8.decode(await out), 'p4ss');
    expect(vault.prompts.last.label, 'Bank');
  });

  test('pair: confirms host name on phone, store permissions', () async {
    await pair();
    expect(ui.confirms.single.action, PromptAction.pair);
    expect(ui.confirms.single.label, 'test-laptop');
    expect(keeper.state.hosts.values.single.name, 'test-laptop');
    expect(_mode(home, '700'), '700');
    expect(_mode('$home/host.json'), '600');
    expect(_mode('$home/keeper.json'), '600');
    final ping = await realpm(['ping']);
    expect(out(ping), contains('Pixel reachable'));
  });

  test('add + ls + get password; host store holds no plaintext', () async {
    await pair();
    var r = await realpm([
      'add',
      'GitHub',
      '--stdin',
      '--url',
      'github.com',
      '--tag',
      'dev',
    ], stdinText: 'correct horse battery staple\n');
    expect(r.exitCode, 0, reason: '${r.stderr}');
    r = await realpm(['ls']);
    expect(out(r), contains('GitHub'));
    expect(out(r), contains('github.com'));
    expect(out(r), isNot(contains('horse')));
    // Nothing on disk contains the plaintext.
    for (final f in Directory(
      home,
    ).listSync(recursive: true).whereType<File>()) {
      expect(
        latin1.decode(f.readAsBytesSync()),
        isNot(contains('horse')),
        reason: f.path,
      );
      expect(_mode(f.path), '600', reason: f.path);
    }
    r = await realpm(['get', 'github', '--stdout', '--reason', 'git push']);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect(out(r), 'correct horse battery staple');
    final p = vault.prompts.last;
    // The terminal shows the number the phone made; the user tapped it
    // among three on the phone (once for the add, once for this).
    expect(p.code, matches(RegExp(r'^\d{2}$')));
    expect(r.stderr, contains('tap ${p.code} on the phone'));
    expect(ui.picked, hasLength(2));
    expect(ui.picked.last, p.code);
    expect(p.label, 'GitHub');
    expect(p.hostName, 'test-laptop');
    expect(p.hostNote, 'git push');
    // Duplicate label refused locally.
    r = await realpm(['add', 'GitHub', '--stdin'], stdinText: 'x');
    expect(r.exitCode, 64);
  });

  test('denied on phone: exit 3, nothing on stdout', () async {
    await pair();
    await realpm(['add', 'A', '--stdin'], stdinText: 'pw');
    approve = false;
    final r = await realpm(['get', 'A', '--stdout']);
    expect(r.exitCode, 3);
    expect(out(r), isEmpty);
    expect(r.stderr, contains('denied'));
  });

  test('totp: code only; get refuses', () async {
    await pair();
    const seed =
        'otpauth://totp/x?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&digits=8';
    var r = await realpm([
      'add',
      'AWS',
      '-t',
      'totp',
      '--stdin',
    ], stdinText: seed);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    final before = await totpAt(TotpParams.parse(seed), DateTime.now());
    r = await realpm(['totp', 'AWS']);
    final after = await totpAt(TotpParams.parse(seed), DateTime.now());
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect([before.code, after.code], contains(out(r).trim()));
    expect(out(r), isNot(contains('GEZD')));
    r = await realpm(['get', 'AWS', '--stdout']);
    expect(r.exitCode, 64);
  });

  test(
    'seed phrase is phone-only: shown on phone, never on host stdout',
    () async {
      await pair();
      var r = await realpm([
        'add',
        'Wallet',
        '-t',
        'seed_phrase',
        '--stdin',
      ], stdinText: 'abandon ability able about');
      expect(r.exitCode, 0, reason: '${r.stderr}');
      r = await realpm(['ls']);
      expect(out(r), contains('phone-only'));
      r = await realpm(['get', 'Wallet', '--stdout']);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      expect(out(r), isNot(contains('abandon')));
      expect(out(r), contains('Shown on Pixel'));
      expect(ui.shown.single, 'abandon ability able about');
    },
  );

  test('file roundtrip via --file / --out (0600, no clobber)', () async {
    await pair();
    final src = File('$home/../src.bin')
      ..writeAsBytesSync(List.generate(200000, (i) => (i * 13) & 0xff));
    var r = await realpm(['add', 'disk.img', '-t', 'file', '--file', src.path]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    final dst = '$home/../dst.bin';
    r = await realpm(['get', 'disk.img', '--out', dst]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect(File(dst).readAsBytesSync(), src.readAsBytesSync());
    expect(_mode(dst), '600');
    r = await realpm(['get', 'disk.img', '--out', dst]);
    expect(r.exitCode, 1);
    expect(r.stderr, contains('exists'));
    File(dst).deleteSync();
    src.deleteSync();
  });

  test('show prints on the computer; --show-on-phone on the phone', () async {
    await pair();
    await realpm(['add', 'A', '--stdin'], stdinText: 'pw');
    var r = await realpm(['show', 'A']);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect(out(r), 'pw\n'); // not a terminal: plain, like get --stdout
    expect(ui.shown, isEmpty);
    r = await realpm(['show', 'A', '--show-on-phone']);
    expect(r.exitCode, 0);
    expect(out(r), isNot(contains('pw')));
    expect(ui.shown.single, 'pw');
  });

  test('show: phone-only and TOTP seeds still go to the phone', () async {
    await pair();
    await realpm([
      'add',
      'Seed',
      '--stdin',
      '--phone-only',
    ], stdinText: 'a b c');
    var r = await realpm(['show', 'Seed']);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect(out(r), isNot(contains('a b c')));
    expect(ui.shown.last, 'a b c');
    await realpm([
      'add',
      'T',
      '--type',
      'totp',
      '--stdin',
    ], stdinText: 'otpauth://totp/x?secret=GEZDGNBVGY3TQOJQ');
    r = await realpm(['show', 'T']);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect(out(r), isNot(contains('GEZDG')));
    expect(ui.shown.last, contains('GEZDG'));
  });

  test('rm: confirmed on phone, removed locally', () async {
    await pair();
    await realpm(['add', 'A', '--stdin'], stdinText: 'pw');
    final id = keeper.state.entries.keys.single;
    var r = await realpm(['rm', 'A']);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect(ui.confirms.last.action, PromptAction.delete);
    expect(keeper.state.entries, isEmpty);
    expect(File('$home/blobs/$id.rpmblob').existsSync(), isFalse);
    r = await realpm(['ls']);
    expect(out(r), contains('No entries'));
  });

  test('tampered blob on disk is rejected', () async {
    await pair();
    await realpm(['add', 'A', '--stdin'], stdinText: 'pw');
    final id = keeper.state.entries.keys.single;
    final f = File('$home/blobs/$id.rpmblob');
    final b = f.readAsBytesSync()..[f.lengthSync() - 1] ^= 1;
    f.writeAsBytesSync(b);
    final r = await realpm(['get', 'A', '--stdout']);
    expect(r.exitCode, 1);
    expect(out(r), isEmpty);
    expect(r.stderr, contains('tampered'));
  });

  test('not paired / keeper down / unknown host key', () async {
    var r = await realpm(['ping']);
    expect(r.exitCode, 4);
    await pair();
    // Another host that only copied keeper.json (no pairing) gets no answer:
    // the keeper drops unknown host keys before replying.
    final other = (await tmp.createTemp('other')).path;
    File('$home/keeper.json').copySync('$other/keeper.json');
    r = await realpm(['ping'], rpmHome: other);
    expect(r.exitCode, 1);
    expect(r.stderr, contains('did not answer'));
    expect(ui.confirms, hasLength(1)); // only the pairing
    // Keeper down.
    await keeperDown();
    r = await realpm(['ping']);
    expect(r.exitCode, 1);
    expect(r.stderr, contains('did not answer'));
  });

  test(
    'pair: QR in the terminal, code works, keeper.json holds topics',
    () async {
      final r = await pairRun();
      expect(r.exitCode, 0, reason: '${r.stderr}');
      final o = utf8.decode(r.stdout as List<int>);
      expect(o, contains('█'));
      expect(o, contains('Paired with Pixel'));
      final k = jsonDecode(File('$home/keeper.json').readAsStringSync());
      expect(k['relay'], relayServer.url);
      expect(k['h2k'], matches(RegExp(r'^rpm-[a-z2-7]{26}$')));
      expect(keeper.state.hosts.values.single.relayIn, k['h2k']);
      expect(ui.picked, isEmpty, reason: "pairing asks for no code");
    },
  );

  test('pair: phone with a different code never pairs', () async {
    final p = Process.start(rpmExe, [
      'pair',
    ], environment: _env({'RPM_HOME': home, 'RPM_RELAY': relayServer.url}));
    final proc = await p;
    await proc.stdin.close();
    // Phone scans some other code.
    await listener.openInvite(
      PairInvite('AAAAAAAAAAAAAAAA', relay: relayServer.url),
    );
    await Future<void>.delayed(const Duration(seconds: 2));
    proc.kill();
    await proc.exitCode;
    expect(keeper.state.hosts, isEmpty);
    expect(ui.confirms, isEmpty);
  });

  test('pair: declined on the phone', () async {
    ui.confirmAnswer = false;
    final r = await pairRun();
    expect(r.exitCode, 3);
    expect(keeper.state.hosts, isEmpty);
    expect(File('$home/keeper.json').existsSync(), isFalse);
  });

  test('old direct-Wi-Fi pairing asks to re-pair', () async {
    File('$home/keeper.json')
      ..createSync(recursive: true)
      ..writeAsStringSync(
        jsonEncode({
          'name': 'Pixel',
          'pub': '00' * 32,
          'addr': '10.0.0.1:7787',
        }),
      );
    final r = await realpm(['ping']);
    expect(r.exitCode, 4);
    expect(r.stderr, contains('Run `realpm pair` again'));
  });

  test('stolen host store without phone approval yields nothing', () async {
    await pair();
    await realpm(['add', 'Bank', '--stdin'], stdinText: 'bank-pw');
    // Attacker copies the entire host store (host key included).
    final loot = (await tmp.createTemp('loot')).path;
    _copyDir(home, loot);
    approve = false;
    final r = await realpm(['get', 'Bank', '--stdout'], rpmHome: loot);
    expect(r.exitCode, 3);
    expect(out(r), isEmpty);
    // The prompt the user saw names the entry from the phone registry.
    expect(vault.prompts.last.label, 'Bank');
  });

  test('copied store: the phone notices and blocks the key', () async {
    await pair();
    await realpm(['add', 'Bank', '--stdin'], stdinText: 'bank-pw');
    final loot = (await tmp.createTemp('loot')).path;
    _copyDir(home, loot);
    // The real computer keeps working.
    for (var i = 0; i < 2; i++) {
      expect((await realpm(['ping'])).exitCode, 0);
    }
    final prompts = vault.prompts.length;
    var r = await realpm(['get', 'Bank', '--stdout'], rpmHome: loot);
    expect(r.exitCode, isNot(0));
    expect(out(r), isEmpty);
    expect(r.stderr, contains('copy'));
    expect(vault.prompts.length, prompts, reason: 'refused before a prompt');
    expect(keeper.state.hosts.values.single.cloned, isTrue);
    // Both are the same key, so the real one is blocked too until re-paired.
    r = await realpm(['ping']);
    expect(r.exitCode, isNot(0));
    expect(r.stderr, contains('pair again'));
  });

  test('lost computer: backup, new computer, pair, everything opens', () async {
    await pair();
    await realpm(['add', 'GitHub', '--stdin'], stdinText: 'gh-pw');
    var r = await realpm([
      'add',
      'Wallet',
      '--stdin',
      '--phone-only',
    ], stdinText: 'abandon art');
    expect(r.stderr, contains('Not in a backup yet'));
    final bak = '${tmp.path}/bak-${DateTime.now().microsecondsSinceEpoch}';
    r = await realpm(['backup', bak]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect(out(r), contains('Wrote 2 entries'));
    expect(_mode(bak), '600');
    final text = File(bak).readAsStringSync();
    expect(text, isNot(contains('gh-pw')));
    expect(text, isNot(contains('abandon')));
    final hostKey =
        (jsonDecode(File('$home/host.json').readAsStringSync()) as Map)['priv']
            as String;
    expect(text, isNot(contains(hostKey)), reason: 'no computer identity');
    expect(
      (await realpm(['backup', bak])).exitCode,
      64,
      reason: 'no overwrite',
    );

    // Computer smashed. New computer, the backup copied onto it.
    final home2 = (await tmp.createTemp('home2')).path;
    r = await realpm(['restore-backup', bak], rpmHome: home2);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect(out(r), contains('Restored 2 entries'));
    r = await realpm(['get', 'GitHub', '--stdout'], rpmHome: home2);
    expect(r.exitCode, 4, reason: 'not paired yet: the backup cannot talk');
    await pair(rpmHome: home2);
    r = await realpm(['get', 'GitHub', '--stdout'], rpmHome: home2);
    expect(out(r), 'gh-pw');
    r = await realpm(['show', 'Wallet'], rpmHome: home2);
    expect(ui.shown.last, 'abandon art');
    // Only into an empty store.
    expect((await realpm(['restore-backup', bak], rpmHome: home2)).exitCode, 1);
  });

  test(
    'lost phone: phrase on a new phone, realpm restore, everything opens',
    () async {
      await pair();
      await realpm(['add', 'GitHub', '--stdin'], stdinText: 'gh-pw');
      await realpm([
        'add',
        'AWS',
        '-t',
        'totp',
        '--stdin',
      ], stdinText: 'otpauth://totp/x?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ');
      await realpm([
        'add',
        'Wallet',
        '--stdin',
        '--phone-only',
      ], stdinText: 'abandon art');
      await realpm(
        ['add', 'img', '-t', 'file', '--stdin'],
        stdinBytes: [0, 1, 255],
      );

      // A new phone that was NOT restored cannot take the entries.
      await newPhone();
      await pair();
      var r = await realpm(['restore']);
      expect(r.exitCode, 1);
      expect(r.stderr, contains('not restoring'));

      await newPhone(restoreFrom: phrase);
      await pair();
      expect(
        out(await realpm(['ping'])),
        contains('waiting for `realpm restore`'),
      );
      r = await realpm(['restore']);
      expect(r.exitCode, 0, reason: '${out(r)}${r.stderr}');
      expect(out(r), contains('Restored 4 of 4'));
      expect(vault.prompts.map((p) => p.label), [
        'GitHub',
        'AWS',
        'Wallet (phone only)',
        'img',
      ]);
      keeper.endRestore();
      r = await realpm(['get', 'GitHub', '--stdout']);
      expect(out(r), 'gh-pw');
      r = await realpm(['get', 'img', '--stdout']);
      expect(r.stdout, [0, 1, 255]);
      r = await realpm(['totp', 'AWS']);
      expect(out(r), matches(RegExp(r'\d{6}')));
      await realpm(['show', 'Wallet']);
      expect(ui.shown.last, 'abandon art');
      // Running it again is harmless.
      keeper.endRestore();
    },
  );

  test(
    'entries made before the phrase: flagged, covered, then restorable',
    () async {
      await pair();
      // An entry from before the phrase existed: no recovery wrap anywhere.
      final rec = EntryRecord(
        id: Uint8List.fromList(List.generate(16, (i) => 7 * i)),
        label: 'Legacy',
        type: SecretType.password,
        policy: Policy.defaultFor(SecretType.password),
        created: DateTime.utc(2026),
        createdBy: keeper.state.hosts.keys.single,
      );
      await vault.createKey(rec.alias, AuthLevel.biometric);
      final dek = Uint8List.fromList(List.generate(32, (i) => i));
      final wrapped = await vault.seal(
        rec.alias,
        dek,
        BlobHeader.wrapAad(rec.id),
        Prompt(action: PromptAction.create, label: 'x', hostName: 'h'),
      );
      keeper.state.entries[rec.idHex] = rec;
      HostStore(Directory(home)).addEntry(
        IndexEntry(
          id: rec.idHex,
          label: 'Legacy',
          type: SecretType.password,
          created: DateTime.utc(2026),
        ),
        await sealBlob(
          entryId: rec.id,
          type: SecretType.password,
          wrappedDek: wrapped,
          dek: dek,
          plaintext: Uint8List.fromList(utf8.encode('old-pw')),
        ),
      );
      expect(out(await realpm(['ls'])), contains('NO RECOVERY'));
      final bak = '${tmp.path}/b-${DateTime.now().microsecondsSinceEpoch}';
      expect(out(await realpm(['backup', bak])), contains('Not covered'));
      var r = await realpm(['add-recovery']);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      expect(out(r), contains('covered: Legacy'));
      expect(vault.prompts.last.action, PromptAction.addRecovery);
      expect(out(await realpm(['ls'])), isNot(contains('NO RECOVERY')));
      expect(
        out(await realpm(['add-recovery'])),
        contains('Every entry is covered'),
      );

      await newPhone(restoreFrom: phrase);
      await pair();
      r = await realpm(['restore']);
      expect(out(r), contains('Restored 1 of 1'));
      expect(out(await realpm(['get', 'Legacy', '--stdout'])), 'old-pw');
    },
  );

  test(
    'worst case: phone AND computer lost; phrase + backup recover every secret',
    () async {
      await pair();
      final big = List<int>.generate(300 * 1024, (i) => (i * 31 + 7) & 255);
      final bigFile =
          '${tmp.path}/big-${DateTime.now().microsecondsSinceEpoch}';
      File(bigFile).writeAsBytesSync(big);
      const seed = 'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ';
      final added = <List<String>>[
        ['GitHub', '--stdin'],
        ['Bank', '--stdin', '--phone-only'],
        ['AWS', '-t', 'totp', '--stdin'],
        ['Notes', '-t', 'note', '--stdin'],
        ['Ledger', '-t', 'seed_phrase', '--stdin'],
        ['Token', '-t', 'bytes', '--stdin'],
        ['Archive', '-t', 'file', '--file', bigFile],
      ];
      final secrets = {
        'GitHub': 'gh-pw',
        'Bank': 'bank-pw',
        'AWS': 'otpauth://totp/x?secret=$seed',
        'Notes': 'line 1\nline 2 ünïcode',
        'Ledger': 'abandon ability able about',
        'Token': 'raw-bytes',
      };
      for (final a in added) {
        final r = await realpm(['add', ...a], stdinText: secrets[a.first]);
        expect(r.exitCode, 0, reason: '${a.first}: ${r.stderr}');
      }
      final bak = '${tmp.path}/w-${DateTime.now().microsecondsSinceEpoch}';
      expect((await realpm(['backup', bak])).exitCode, 0);

      // Both devices gone. Left: the phrase (words) and the backup file.
      final words = (await phrase.words()).join(' ');
      final home2 = (await tmp.createTemp('home-new')).path;
      expect(
        (await realpm(['restore-backup', bak], rpmHome: home2)).exitCode,
        0,
      );
      await newPhone(
        restoreFrom: await RecoveryPhrase.parse(words.toUpperCase()),
      );
      await pair(rpmHome: home2);

      // Interrupted: the user denies one prompt halfway. Nothing is lost,
      // running it again carries on.
      denyLabel = 'Notes';
      var r = await realpm(['restore'], rpmHome: home2);
      expect(r.exitCode, 3, reason: '${out(r)}${r.stderr}');
      expect(out(r), contains('restored: AWS'));
      denyLabel = null;
      // The app is killed mid-restore: the session is gone with it.
      await restartPhone();
      r = await realpm(['restore'], rpmHome: home2);
      expect(r.stderr, contains('not restoring'));
      // The user types the phrase again.
      await keeper.beginRestore(await phrase.keyPair());
      r = await realpm(['restore'], rpmHome: home2);
      expect(r.exitCode, 0, reason: '${out(r)}${r.stderr}');
      expect(out(r), contains('already there: GitHub'));
      expect(out(r), contains('Restored 4 of 7'));
      keeper.endRestore();

      // Phone restarted again after restoring: everything persisted.
      await restartPhone();
      Future<void> checkAll(String h) async {
        expect(
          out(await realpm(['get', 'GitHub', '--stdout'], rpmHome: h)),
          'gh-pw',
        );
        for (final n in ['Notes', 'Token']) {
          expect(
            out(await realpm(['get', n, '--stdout'], rpmHome: h)),
            secrets[n],
            reason: n,
          );
        }
        final f = await realpm(['get', 'Archive', '--stdout'], rpmHome: h);
        expect(f.stdout, big, reason: 'large multi-chunk file');
        final t = out(await realpm(['totp', 'AWS'], rpmHome: h));
        expect(t, matches(RegExp(r'^\d{6}')));
        // Same seed as before the loss: the code matches one computed here
        // from it for the windows around now.
        final params = TotpParams.parse(secrets['AWS']!);
        final now = DateTime.now();
        final valid = {
          for (final d in [-30, 0, 30])
            (await totpAt(params, now.add(Duration(seconds: d)))).code,
        };
        expect(valid, contains(t.substring(0, 6)));
        // Phone-only stayed phone-only.
        final b = await realpm(['get', 'Bank', '--stdout'], rpmHome: h);
        expect(out(b), isNot(contains('bank-pw')));
        expect(out(b), contains('Shown on'));
        expect(ui.shown.last, 'bank-pw');
        await realpm(['show', 'Ledger'], rpmHome: h);
        expect(ui.shown.last, 'abandon ability able about');
      }

      await checkAll(home2);
      // A secret added on the new phone is covered by the same phrase.
      r = await realpm(
        ['add', 'New', '--stdin'],
        rpmHome: home2,
        stdinText: 'n',
      );
      expect(r.exitCode, 0, reason: '${r.stderr}');
      expect(
        out(await realpm(['ls'], rpmHome: home2)),
        isNot(contains('NO RECOVERY')),
      );

      // And again: this phone lost too. A third phone, same phrase.
      await newPhone(restoreFrom: phrase);
      await pair(rpmHome: home2);
      r = await realpm(['restore'], rpmHome: home2);
      expect(out(r), contains('Restored 8 of 8'));
      keeper.endRestore();
      await checkAll(home2);
      expect(
        out(await realpm(['get', 'New', '--stdout'], rpmHome: home2)),
        'n',
      );

      // A wrong phrase opens nothing.
      await newPhone(restoreFrom: RecoveryPhrase.generate());
      await pair(rpmHome: home2);
      r = await realpm(['restore'], rpmHome: home2);
      expect(out(r), contains('Restored 0 of 8'));
      expect(vault.prompts, isEmpty, reason: 'checked before any prompt');
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test('a phone without a recovery phrase refuses new entries', () async {
    await newPhone();
    await pair();
    final r = await realpm(['add', 'X', '--stdin'], stdinText: 'x');
    expect(r.exitCode, 1);
    expect(r.stderr, contains('set up the recovery phrase on the phone'));
    expect(out(await realpm(['ping'])), contains('not set up yet'));
  });

  test('usage errors', () async {
    expect((await realpm([])).exitCode, 64);
    expect((await realpm(['bogus'])).exitCode, 64);
    expect((await realpm(['--help'])).exitCode, 0);
    await pair();
    expect((await realpm(['get', 'nope', '--stdout'])).exitCode, 1);
    expect((await realpm(['add', 'x', '--stdin'], stdinText: '')).exitCode, 64);
  });
}
