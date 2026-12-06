// End-to-end: the real compiled `rps` binary <-> an in-process keeper
// (rps_core Keeper + SoftwareVault) over TCP on localhost.
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:rps_core/io.dart';
import 'package:rps_core/rps_core.dart';
import 'package:test/test.dart';

class _Ui implements KeeperUi {
  bool confirmAnswer = true;
  final confirms = <Prompt>[];
  final shown = <String>[];
  Uint8List? input;
  @override
  Future<bool> confirm(Prompt p) async {
    confirms.add(p);
    return confirmAnswer;
  }

  @override
  Future<Uint8List?> inputSecret(Prompt p) async => input;
  @override
  Future<void> showSecret(Prompt p, Uint8List plaintext) async =>
      shown.add(utf8.decode(plaintext));
}

late Directory tmp;
late String rpsExe;

String _mode(String path) =>
    (Process.runSync('stat', ['-c', '%a', path]).stdout as String).trim();

void main() {
  late Keeper keeper;
  late KeeperServer server;
  late SoftwareVault vault;
  late _Ui ui;
  late String home;
  var approve = true;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('rps_e2e');
    rpsExe = '${tmp.path}/rps';
    final r = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      'bin/rps.dart',
      '-o',
      rpsExe,
    ]);
    if (r.exitCode != 0) fail('compile failed: ${r.stdout}\n${r.stderr}');
  });
  tearDownAll(() => tmp.delete(recursive: true));

  setUp(() async {
    approve = true;
    ui = _Ui();
    vault = SoftwareVault(approve: (_) async => approve);
    keeper = Keeper(
      name: 'Pixel',
      staticKey: await NoiseKeyPair.generate(),
      vault: vault,
      ui: ui,
    );
    server = await KeeperServer.bind(keeper, address: '127.0.0.1');
    home = (await tmp.createTemp('home')).path;
  });
  tearDown(() => server.close());

  Future<ProcessResult> rps(
    List<String> args, {
    String? stdinText,
    List<int>? stdinBytes,
    String? rpsHome,
    String? extraPath,
  }) async {
    final p = await Process.start(
      rpsExe,
      args,
      environment: {
        'RPS_HOME': rpsHome ?? home,
        'PATH': [?extraPath, '/usr/bin', '/bin'].join(':'),
      },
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

  Future<void> pair({String? rpsHome}) async {
    final offer = keeper.startPairing(address: '127.0.0.1:${server.port}');
    final r = await rps(
      ['pair', '--name', 'test-laptop', '-'],
      stdinText: offer.toQr(),
      rpsHome: rpsHome,
    );
    expect(r.exitCode, 0, reason: '${r.stderr}');
  }

  test('pair: confirms host name on phone, store permissions', () async {
    await pair();
    expect(ui.confirms.single.action, PromptAction.pair);
    expect(ui.confirms.single.label, 'test-laptop');
    expect(keeper.state.hosts.values.single.name, 'test-laptop');
    expect(_mode(home), '700');
    expect(_mode('$home/host.json'), '600');
    expect(_mode('$home/keeper.json'), '600');
    final ping = await rps(['ping']);
    expect(out(ping), contains('Pixel reachable'));
  });

  test('add + ls + get password; host store holds no plaintext', () async {
    await pair();
    var r = await rps([
      'add',
      'GitHub',
      '--stdin',
      '--url',
      'github.com',
      '--tag',
      'dev',
    ], stdinText: 'correct horse battery staple\n');
    expect(r.exitCode, 0, reason: '${r.stderr}');
    r = await rps(['ls']);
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
    r = await rps(['get', 'github', '--stdout', '--reason', 'git push']);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect(out(r), 'correct horse battery staple');
    final p = vault.prompts.last;
    // Number matching: terminal shows the same code as the phone prompt.
    expect(p.matchCode, matches(RegExp(r'^\d\d$')));
    expect(r.stderr, contains('code ${p.matchCode}'));
    expect(p.label, 'GitHub');
    expect(p.hostName, 'test-laptop');
    expect(p.hostNote, 'git push');
    // Duplicate label refused locally.
    r = await rps(['add', 'GitHub', '--stdin'], stdinText: 'x');
    expect(r.exitCode, 64);
  });

  test('denied on phone: exit 3, nothing on stdout', () async {
    await pair();
    await rps(['add', 'A', '--stdin'], stdinText: 'pw');
    approve = false;
    final r = await rps(['get', 'A', '--stdout']);
    expect(r.exitCode, 3);
    expect(out(r), isEmpty);
    expect(r.stderr, contains('denied'));
  });

  test('totp: code only; get refuses', () async {
    await pair();
    const seed =
        'otpauth://totp/x?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&digits=8';
    var r = await rps(['add', 'AWS', '-t', 'totp', '--stdin'], stdinText: seed);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    final before = await totpAt(TotpParams.parse(seed), DateTime.now());
    r = await rps(['totp', 'AWS']);
    final after = await totpAt(TotpParams.parse(seed), DateTime.now());
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect([before.code, after.code], contains(out(r).trim()));
    expect(out(r), isNot(contains('GEZD')));
    r = await rps(['get', 'AWS', '--stdout']);
    expect(r.exitCode, 64);
  });

  test(
    'seed phrase is phone-only: shown on phone, never on host stdout',
    () async {
      await pair();
      var r = await rps([
        'add',
        'Wallet',
        '-t',
        'seed_phrase',
        '--stdin',
      ], stdinText: 'abandon ability able about');
      expect(r.exitCode, 0, reason: '${r.stderr}');
      r = await rps(['ls']);
      expect(out(r), contains('phone-only'));
      r = await rps(['get', 'Wallet', '--stdout']);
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
    var r = await rps(['add', 'disk.img', '-t', 'file', '--file', src.path]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    final dst = '$home/../dst.bin';
    r = await rps(['get', 'disk.img', '--out', dst]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect(File(dst).readAsBytesSync(), src.readAsBytesSync());
    expect(_mode(dst), '600');
    r = await rps(['get', 'disk.img', '--out', dst]);
    expect(r.exitCode, 1);
    expect(r.stderr, contains('exists'));
    File(dst).deleteSync();
    src.deleteSync();
  });

  test('show displays on phone', () async {
    await pair();
    await rps(['add', 'A', '--stdin'], stdinText: 'pw');
    final r = await rps(['show', 'A']);
    expect(r.exitCode, 0);
    expect(out(r), isNot(contains('pw\n')));
    expect(ui.shown.single, 'pw');
  });

  test('add --on-phone', () async {
    await pair();
    ui.input = Uint8List.fromList(utf8.encode('typed-on-phone'));
    var r = await rps(['add', 'Phone', '--on-phone']);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    r = await rps(['get', 'Phone', '--stdout']);
    expect(out(r), 'typed-on-phone');
  });

  test('rm: confirmed on phone, removed locally', () async {
    await pair();
    await rps(['add', 'A', '--stdin'], stdinText: 'pw');
    final id = keeper.state.entries.keys.single;
    var r = await rps(['rm', 'A']);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect(ui.confirms.last.action, PromptAction.delete);
    expect(keeper.state.entries, isEmpty);
    expect(File('$home/blobs/$id.rpsblob').existsSync(), isFalse);
    r = await rps(['ls']);
    expect(out(r), contains('No entries'));
  });

  test('tampered blob on disk is rejected', () async {
    await pair();
    await rps(['add', 'A', '--stdin'], stdinText: 'pw');
    final id = keeper.state.entries.keys.single;
    final f = File('$home/blobs/$id.rpsblob');
    final b = f.readAsBytesSync()..[f.lengthSync() - 1] ^= 1;
    f.writeAsBytesSync(b);
    final r = await rps(['get', 'A', '--stdout']);
    expect(r.exitCode, 1);
    expect(out(r), isEmpty);
    expect(r.stderr, contains('tampered'));
  });

  test('not paired / keeper down / unknown host key', () async {
    var r = await rps(['ping']);
    expect(r.exitCode, 4);
    await pair();
    // Another host that only copied keeper.json (no pairing) is dropped.
    final other = (await tmp.createTemp('other')).path;
    File('$home/keeper.json').copySync('$other/keeper.json');
    r = await rps(['ping'], rpsHome: other);
    expect(r.exitCode, 5);
    expect(r.stderr, contains('closed the connection'));
    // Keeper down.
    await server.close();
    r = await rps(['ping']);
    expect(r.exitCode, 5);
    expect(r.stderr, contains('cannot reach'));
  });

  test('stolen host store without phone approval yields nothing', () async {
    await pair();
    await rps(['add', 'Bank', '--stdin'], stdinText: 'bank-pw');
    // Attacker copies the entire host store (host key included).
    final loot = (await tmp.createTemp('loot')).path;
    await Process.run('cp', ['-a', '$home/.', loot]);
    approve = false;
    final r = await rps(['get', 'Bank', '--stdout'], rpsHome: loot);
    expect(r.exitCode, 3);
    expect(out(r), isEmpty);
    // The prompt the user saw names the entry from the phone registry.
    expect(vault.prompts.last.label, 'Bank');
  });

  test('pair ADDR CODE: typed fallback pairs and works after', () async {
    final offer = keeper.startPairing(address: '127.0.0.1:${server.port}');
    final r = await rps([
      'pair',
      '--name',
      'typed',
      '127.0.0.1:${server.port}',
      formatPairCode(offer.code).toLowerCase(),
    ]);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect(ui.confirms.single.label, 'typed');
    expect(r.stderr, contains('Confirm "typed" on the phone'));
    expect(out(await rps(['ping'])), contains('Pixel'));
  });

  test('pair with no args asks for address and code', () async {
    final offer = keeper.startPairing(address: '127.0.0.1:${server.port}');
    final r = await rps([
      'pair',
      '--name',
      'asked',
    ], stdinText: '127.0.0.1:${server.port}\n${offer.code}\n');
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect(r.stderr, contains('Phone address: '));
    expect(r.stderr, contains('Code: '));
    expect(ui.confirms.single.label, 'asked');
  });

  test('pair with a wrong code fails cleanly, no prompt', () async {
    final offer = keeper.startPairing(address: '127.0.0.1:${server.port}');
    final wrong = offer.code == 'A' * 16 ? 'B' * 16 : 'A' * 16;
    final r = await rps(['pair', '127.0.0.1:${server.port}', wrong]);
    expect(r.exitCode, 1);
    expect(r.stderr, contains('pairing failed'));
    expect(ui.confirms, isEmpty);
  });

  test('pair with a malformed code is a usage error', () async {
    final r = await rps(['pair', '127.0.0.1:${server.port}', 'ABCD']);
    expect(r.exitCode, 64);
    expect(r.stderr, contains('16 letters'));
  });

  test('pair by code with no offer open on the phone', () async {
    final r = await rps(['pair', '127.0.0.1:${server.port}', 'A' * 16]);
    expect(r.exitCode, 1);
    expect(r.stderr, contains('no pairing code open'));
  });

  test('pair --scan without zbarcam explains the fallback', () async {
    final r = await rps(['pair', '--scan']);
    expect(r.exitCode, 1);
    expect(r.stderr, contains('zbarcam not found'));
    expect(r.stderr, contains('rps pair --image'));
  });

  Future<String> fakeBin(String name, String script) async {
    final dir = (await tmp.createTemp('bin')).path;
    final f = File('$dir/$name')..writeAsStringSync('#!/bin/sh\n$script\n');
    await Process.run('chmod', ['+x', f.path]);
    return dir;
  }

  test('pair --scan: zbarcam segfault gives a clear fallback', () async {
    final bin = await fakeBin(
      'zbarcam',
      'echo "WARNING: something about v4l" >&2; kill -SEGV \$\$',
    );
    final r = await rps(['pair', '--scan'], extraPath: bin);
    expect(r.exitCode, 1);
    expect(r.stderr, contains('zbarcam crashed (signal 11)'));
    expect(r.stderr, contains('v4l'));
    expect(r.stderr, contains('rps pair --image'));
  });

  test('pair --image reads the QR with zbarimg and pairs', () async {
    final offer = keeper.startPairing(address: '127.0.0.1:${server.port}');
    final qr = File('${(await tmp.createTemp('q')).path}/qr.txt')
      ..writeAsStringSync(offer.toQr());
    // Fake zbarimg prints the QR text whatever the image holds.
    final bin = await fakeBin('zbarimg', 'cat "${qr.path}"');
    final photo = File('${(await tmp.createTemp('p')).path}/photo.jpg')
      ..writeAsStringSync('x');
    final r = await rps([
      'pair',
      '--name',
      'cam-laptop',
      '--image',
      photo.path,
    ], extraPath: bin);
    expect(r.exitCode, 0, reason: '${r.stderr}');
    expect(ui.confirms.single.label, 'cam-laptop');
  });

  test('pair --image with no QR in the photo', () async {
    final bin = await fakeBin('zbarimg', 'exit 4');
    final photo = File('${(await tmp.createTemp('p')).path}/photo.jpg')
      ..writeAsStringSync('x');
    final r = await rps(['pair', '--image', photo.path], extraPath: bin);
    expect(r.exitCode, 1);
    expect(r.stderr, contains('no QR code found'));
  });

  test(
    'recover: offline key decrypts wrapped entries without the phone',
    () async {
      await pair();
      await rps(['add', 'before', '--stdin'], stdinText: 'not-wrapped');
      final rk = await HpkeKeyPair.generate();
      await keeper.setRecoveryKey(rk.pk);
      expect(out(await rps(['ping'])), contains('Recovery key: on'));
      await rps(['add', 'Bank/Main', '--stdin'], stdinText: 'bank-pw');
      await rps(
        ['add', 'img', '-t', 'file', '--stdin'],
        stdinBytes: [0, 1, 2, 255],
      );
      await server.close(); // phone gone
      final keyFile = File('${tmp.path}/rk.txt')
        ..writeAsStringSync(await encodeRecoveryKey(rk.sk));
      final outDir =
          '${tmp.path}/recovered-${DateTime.now().microsecondsSinceEpoch}';
      final r = await rps([
        'recover',
        '--key-file',
        keyFile.path,
        '--out',
        outDir,
      ]);
      expect(r.exitCode, 1, reason: 'one entry predates the recovery key');
      expect(out(r), contains('Recovered 2 of 3'));
      expect(out(r), contains('not recovered: before'));
      expect(File('$outDir/Bank_Main.txt').readAsStringSync(), 'bank-pw');
      expect(File('$outDir/img.bin').readAsBytesSync(), [0, 1, 2, 255]);
      expect(_mode('$outDir/Bank_Main.txt'), '600');
      expect(_mode(outDir), '700');
      // Wrong key / typo.
      final bad = await rps([
        'recover',
        '--out',
        '${outDir}x',
      ], stdinText: 'AAAA-BBBB');
      expect(bad.exitCode, 64);
    },
  );

  test('usage errors', () async {
    expect((await rps([])).exitCode, 64);
    expect((await rps(['bogus'])).exitCode, 64);
    expect((await rps(['--help'])).exitCode, 0);
    await pair();
    expect((await rps(['get', 'nope', '--stdout'])).exitCode, 1);
    expect((await rps(['add', 'x', '--stdin'], stdinText: '')).exitCode, 64);
  });
}
