import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/args.dart';
import 'package:rps_core/io.dart';
import 'package:rps_core/rps_core.dart';

import 'sinks.dart';
import 'style.dart';
import 'store.dart';

/// Exit codes.
abstract final class Exit {
  static const ok = 0;
  static const error = 1;
  static const denied = 3;
  static const notPaired = 4;
  static const network = 5;
  static const usage = 64;
}

class _Fail implements Exception {
  final String message;
  _Fail(this.message);
}

class _Usage implements Exception {
  final String message;
  _Usage(this.message);
}

ArgParser _parser() {
  final p = ArgParser()
    ..addFlag('help', abbr: 'h', negatable: false)
    ..addOption('addr', help: 'Keeper address host:port (overrides saved one)');
  p.addCommand('pair')
    ..addOption('name', help: 'Name the phone shows for this computer')
    ..addFlag(
      'scan',
      negatable: false,
      help: 'Scan the QR with the webcam (zbarcam)',
    )
    ..addOption('image', help: 'Read the QR from a photo (zbarimg)')
    ..addFlag('help', abbr: 'h', negatable: false);
  p.addCommand('ping');
  p.addCommand('ls').addFlag('json', negatable: false);
  p.addCommand('add')
    ..addOption(
      'type',
      abbr: 't',
      defaultsTo: 'password',
      allowed: ['password', 'totp', 'note', 'seed_phrase', 'file', 'bytes'],
    )
    ..addOption('url')
    ..addMultiOption('tag')
    ..addOption('file', help: 'Read the secret from this file')
    ..addFlag('stdin', negatable: false, help: 'Read the secret from stdin')
    ..addFlag(
      'on-phone',
      negatable: false,
      help: 'Type the secret on the phone',
    )
    ..addFlag(
      'phone-only',
      negatable: false,
      help: 'Never release to a host; show on phone only',
    )
    ..addOption('reason');
  p.addCommand('get')
    ..addFlag('stdout', negatable: false)
    ..addFlag('clip', negatable: false)
    ..addFlag('type', negatable: false, help: 'Type into the focused window')
    ..addOption('out', help: 'Write to FILE with mode 0600')
    ..addFlag('force', negatable: false)
    ..addOption('reason', help: 'Shown on the phone as untrusted host text');
  p.addCommand('show').addOption('reason');
  p.addCommand('totp')
    ..addFlag('clip', negatable: false)
    ..addOption('reason');
  p
      .addCommand('rm')
      .addFlag(
        'local',
        negatable: false,
        help: 'Also drop the local copy if the phone no longer knows it',
      );
  p
      .addCommand('keeper')
      .addOption('set-addr', help: 'Update the saved keeper address');
  p.addCommand('recover')
    ..addOption('key-file', help: 'File holding the recovery key text')
    ..addOption('out', help: 'Directory to write decrypted entries into');
  return p;
}

const _usage = '''
rps - secrets stay encrypted on this computer; your phone decrypts one at a time.

Usage: rps [--addr host:port] <command> [options]

  pair --scan          Pair with the phone by scanning its QR with the webcam (needs zbarcam)
  pair --image FILE    ...or read the QR from a photo (needs zbarimg)
  pair [ADDR CODE]     ...or type the address and code the phone shows (asks if omitted)
  pair -               ...or pipe the QR text in
  ping                 Check the phone is reachable
  ls [--json]          List labels (never secrets)
  add <label>          Store a secret (prompted, --stdin, --file F or --on-phone)
                         -t password|totp|note|seed_phrase|file|bytes  --url U --tag T --phone-only
  get <label>          Release a secret: --stdout | --clip | --type | --out FILE  [--reason R]
                         default: --clip on a terminal, --stdout when piped
  show <label>         Display the secret on the phone only
  totp <label>         Get the current code (the seed never leaves the phone) [--clip]
  rm <label>           Delete on the phone (confirm there) and locally
  keeper --set-addr A  Update the phone's address
  recover --out DIR    Phone lost: decrypt every entry with the offline recovery key
                         (--key-file F, or type it when asked). No phone needed.

Environment: RPS_HOME (store dir), RPS_KEEPER_ADDR (address override)
''';

/// Entry point. Returns the process exit code.
Future<int> runRps(
  List<String> argv, {
  Map<String, String>? environment,
}) async {
  final env = environment ?? Platform.environment;
  final ArgResults a;
  try {
    a = _parser().parse(argv);
  } on FormatException catch (e) {
    stderr.writeln('rps: ${e.message}\n\n$_usage');
    return Exit.usage;
  }
  final cmd = a.command;
  if (a['help'] == true || cmd == null) {
    stdout.write(_usage);
    return cmd == null && a['help'] != true ? Exit.usage : Exit.ok;
  }
  final store = HostStore.fromEnv(env);
  final addrOverride = (a['addr'] as String?) ?? env['RPS_KEEPER_ADDR'];
  try {
    switch (cmd.name) {
      case 'pair':
        return await _pair(store, cmd, addrOverride);
      case 'ping':
        return await _withKeeper(store, addrOverride, (c, k) async {
          final r = await c.request(Op.ping, {});
          stdout.writeln(
            '${r.json['name']} reachable (protocol v${r.json['version']})',
          );
          final rec = r.json['recovery'];
          stdout.writeln(
            rec == null
                ? 'Recovery key: off'
                : 'Recovery key: on (fingerprint $rec)',
          );
          return Exit.ok;
        });
      case 'ls':
        return _ls(store, cmd);
      case 'add':
        return await _add(store, cmd, addrOverride);
      case 'get':
        return await _get(store, cmd, addrOverride);
      case 'show':
        return await _show(store, cmd, addrOverride);
      case 'totp':
        return await _totp(store, cmd, addrOverride);
      case 'rm':
        return await _rm(store, cmd, addrOverride);
      case 'keeper':
        return _keeperCmd(store, cmd);
      case 'recover':
        return await _recover(store, cmd);
    }
    return Exit.usage;
  } on _Usage catch (e) {
    stderr.writeln('rps: ${e.message}');
    return Exit.usage;
  } on _Fail catch (e) {
    stderr.writeln(red('rps: ${e.message}'));
    return Exit.error;
  } on RpsError catch (e) {
    stderr.writeln(red('rps: ${_explain(e)}'));
    return e.code == ErrorCode.denied ? Exit.denied : Exit.error;
  } on StoreException catch (e) {
    stderr.writeln('rps: $e');
    return Exit.error;
  } on SinkException catch (e) {
    stderr.writeln('rps: $e');
    return Exit.error;
  } on SocketException catch (e) {
    stderr.writeln(
      'rps: cannot reach the phone (${e.message}). Is the RPS app '
      'running and on the same Wi-Fi? Some office and guest networks stop '
      'devices reaching each other: the phone\'s hotspot avoids that. '
      'Use --addr if the phone\'s address changed.',
    );
    return Exit.network;
  } on FramingException {
    stderr.writeln(
      'rps: the phone closed the connection. If you removed this '
      'computer on the phone, pair again.',
    );
    return Exit.network;
  } on TimeoutException {
    stderr.writeln('rps: timed out waiting for the phone.');
    return Exit.network;
  } on NoiseException {
    stderr.writeln('rps: secure handshake failed (wrong phone key?).');
    return Exit.network;
  }
}

String _explain(RpsError e) => switch (e.code) {
  ErrorCode.denied => 'denied on the phone',
  ErrorCode.rateLimited => 'rate limited by the phone: ${e.message}',
  ErrorCode.unknownEntry => 'the phone does not know this entry (deleted there?). `rps rm --local` drops the local copy',
  ErrorCode.mismatch =>
    'the stored blob does not match this entry (tampered or corrupt)',
  ErrorCode.policy => e.message,
  _ => '${e.code}: ${e.message}',
};

String? _arg(ArgResults c, String what) {
  if (c.rest.isEmpty) return null;
  if (c.rest.length > 1) {
    throw _Usage('expected one $what, got ${c.rest.length}');
  }
  return c.rest.single;
}

String _need(ArgResults c, String what) =>
    _arg(c, what) ?? (throw _Usage('missing $what'));

Future<int> _withKeeper(
  HostStore store,
  String? addrOverride,
  Future<int> Function(RpsClient, KeeperInfo) f,
) async {
  final k = store.keeper;
  if (k == null) {
    stderr.writeln(
      'rps: not paired. Run `rps pair` with the code from the phone.',
    );
    return Exit.notPaired;
  }
  final (hostKey, _) = await store.hostIdentity();
  final (h, p) = parseAddress(addrOverride ?? k.address);
  final c = await RpsClient.connect(
    await connectTcp(h, p),
    hostKey: hostKey,
    keeperPub: k.pub,
  );
  try {
    return await f(c, k);
  } finally {
    await c.close();
  }
}

Future<int> _pair(HostStore store, ArgResults c, String? addrOverride) async {
  final (hostKey, savedName) = await store.hostIdentity(
    defaultName: c['name'] as String?,
  );
  var name = savedName;
  if (c['name'] != null && c['name'] != savedName) {
    name = c['name'] as String;
    await store.setHostName(name);
  }
  final rest = c.rest;
  final manual =
      c['image'] == null &&
      c['scan'] != true &&
      (rest.isEmpty || rest.length == 2);
  if (manual) return _pairManual(store, rest, addrOverride, hostKey, name);

  var code = c['image'] != null
      ? await scanQrImage(c['image'] as String)
      : c['scan'] == true
      ? await scanQr()
      : _need(c, 'pairing code');
  if (code == '-') code = await utf8.decoder.bind(stdin).join();
  final q = PairingOffer.parseQr(code.trim());
  final addr = addrOverride ?? q.addr;
  final (h, p) = parseAddress(addr);
  final (client, r) = await RpsClient.pair(
    await connectTcp(h, p),
    hostKey: hostKey,
    keeperPub: q.pub,
    psk: q.psk,
    hostName: name,
    onMatchCode: (code) => waitingFor('Confirm "$name" on ${q.name}', code),
  );
  await client.close();
  store.keeper = KeeperInfo('${r.json['name'] ?? q.name}', q.pub, addr);
  stdout.writeln('Paired with ${r.json['name'] ?? q.name}.');
  return Exit.ok;
}

/// Typed fallback: the address and 16-character code shown on the phone.
Future<int> _pairManual(
  HostStore store,
  List<String> rest,
  String? addrOverride,
  NoiseKeyPair hostKey,
  String name,
) async {
  String ask(String q) {
    stderr.write(q);
    final l = stdin.readLineSync(encoding: utf8)?.trim() ?? '';
    if (l.isEmpty) throw _Usage('nothing entered');
    return l;
  }

  if (rest.isEmpty) {
    stderr.writeln('On the phone: Pair computer > "No camera? Type it in".');
  }
  final addr =
      addrOverride ?? (rest.isEmpty ? ask('Phone address: ') : rest[0]);
  final rawCode = rest.isEmpty ? ask('Code: ') : rest[1];
  final String code;
  try {
    code = normalizePairCode(rawCode);
  } on FormatException catch (e) {
    throw _Usage(e.message);
  }
  final (h, p) = parseAddress(addr);
  final conn = await connectTcp(h, p);
  final Uint8List pub;
  try {
    pub = await fetchKeeperPub(conn);
  } on SocketException {
    rethrow;
  } catch (_) {
    throw _Fail(
      'the phone has no pairing code open. Tap "Pair computer" on the phone, '
      'then run this again.',
    );
  }
  final (
    client,
    r,
  ) = await RpsClient.pair(
    await connectTcp(h, p),
    hostKey: hostKey,
    keeperPub: pub,
    psk: await pairCodePsk(code),
    pskFromCode: true,
    hostName: name,
    onMatchCode: (m) => waitingFor('Confirm "$name" on the phone', m),
  ).catchError((Object e) {
    if (e is RpsError) throw e;
    throw _Fail(
      'pairing failed. Check the code (it works once and expires in 2 minutes) '
      'and tap "New code" on the phone to try again.',
    );
  });
  await client.close();
  final keeperName = '${r.json['name'] ?? 'phone'}';
  store.keeper = KeeperInfo(keeperName, pub, addr);
  stdout.writeln('Paired with $keeperName.');
  return Exit.ok;
}

int _ls(HostStore store, ArgResults c) {
  final entries = store.index
    ..sort((a, b) => a.label.toLowerCase().compareTo(b.label.toLowerCase()));
  if (c['json'] == true) {
    stdout.writeln(jsonEncode([for (final e in entries) e.toJson()]));
    return Exit.ok;
  }
  if (entries.isEmpty) {
    stdout.writeln('No entries. Add one with `rps add <label>`.');
    return Exit.ok;
  }
  for (final e in entries) {
    final extra = [
      if (e.release == Release.phoneOnly) 'phone-only',
      if (e.url != null) e.url!,
      ...e.tags.map((t) => '#$t'),
    ].join('  ');
    stdout.writeln(
      '${e.id.substring(0, 8)}  ${typeToWire(e.type).padRight(11)}  ${e.label}${extra.isEmpty ? '' : '  $extra'}',
    );
  }
  return Exit.ok;
}

bool _isText(SecretType t) => t != SecretType.file && t != SecretType.bytes;

Future<Uint8List?> _readSecret(ArgResults c, SecretType type) async {
  if (c['on-phone'] == true) return null;
  if (c['file'] != null) {
    final f = File(c['file'] as String);
    if (!f.existsSync()) throw _Usage('no such file: ${f.path}');
    return f.readAsBytesSync();
  }
  if (c['stdin'] == true || !stdin.hasTerminal) {
    final b = BytesBuilder(copy: false);
    await for (final chunk in stdin) {
      b.add(chunk);
    }
    var data = b.toBytes();
    if (_isText(type)) {
      // Drop exactly one trailing newline (from echo / heredoc).
      if (data.isNotEmpty && data.last == 10) {
        data = data.sublist(0, data.length - 1);
      }
      if (data.isNotEmpty && data.last == 13) {
        data = data.sublist(0, data.length - 1);
      }
    }
    return data;
  }
  if (!_isText(type)) throw _Usage('use --file for type ${typeToWire(type)}');
  final s1 = readHidden('Secret: ');
  if (type == SecretType.password || type == SecretType.seedPhrase) {
    final s2 = readHidden('Again: ');
    if (s1 != s2) throw _Usage('entries did not match');
  }
  return Uint8List.fromList(utf8.encode(s1));
}

Future<int> _add(HostStore store, ArgResults c, String? addrOverride) async {
  final label = _need(c, 'label');
  final type = typeFromWire(c['type']);
  if (store.index.any((e) => e.label.toLowerCase() == label.toLowerCase())) {
    throw _Usage('an entry named "$label" already exists');
  }
  final secret = await _readSecret(c, type);
  if (secret != null && secret.isEmpty) throw _Usage('empty secret');
  return _withKeeper(store, addrOverride, (client, k) async {
    final RpsMessage r;
    try {
      r = await client.request(
        Op.create,
        {
          'type': typeToWire(type),
          'label': label,
          'input': secret == null ? 'phone' : 'host',
          if (c['phone-only'] == true) 'release': 'phone_only',
          'reason': ?c['reason'],
        },
        body: secret,
        timeout: const Duration(minutes: 3),
        onMatchCode: (code) => waitingFor(
          secret == null
              ? 'Type the secret on ${k.name}'
              : 'Approve on ${k.name}',
          code,
        ),
      );
    } finally {
      secret?.fillRange(0, secret.length, 0);
    }
    final id = r.json['entry_id'] as String;
    store.addEntry(
      IndexEntry(
        id: id,
        label: label,
        type: type,
        url: c['url'] as String?,
        tags: (c['tag'] as List<String>),
        created: DateTime.now(),
        release: releaseFromWire(r.json['release']),
      ),
      r.body,
    );
    stdout.writeln('Saved "$label" (${id.substring(0, 8)}).');
    return Exit.ok;
  });
}

Future<int> _get(HostStore store, ArgResults c, String? addrOverride) async {
  final e = store.resolve(_need(c, 'label'));
  final sinks = ['stdout', 'clip', 'type'].where((s) => c[s] == true).toList();
  if (c['out'] != null) sinks.add('out');
  if (sinks.length > 1) {
    throw _Usage('choose one of --stdout, --clip, --type, --out');
  }
  if (e.type == SecretType.totp) {
    throw _Usage('"${e.label}" is a TOTP seed; use `rps totp`');
  }
  var sink = sinks.isEmpty ? null : sinks.single;
  if (sink == null) {
    if (!_isText(e.type)) {
      throw _Usage('use --out FILE or --stdout for ${typeToWire(e.type)}');
    }
    sink = stdout.hasTerminal ? 'clip' : 'stdout';
  }
  if (sink == 'clip' && !clipboardAvailable()) {
    throw SinkException('no clipboard tool found; use --stdout or --type');
  }
  if (e.release == Release.phoneOnly) {
    stderr.writeln(
      '"${e.label}" is phone-only; it will be shown on the phone.',
    );
  }
  final blob = store.readBlob(e.id);
  return _withKeeper(store, addrOverride, (client, k) async {
    final r = await client.request(
      Op.reveal,
      {'entry_id': e.id, 'mode': 'host', 'reason': ?c['reason']},
      body: blob,
      onMatchCode: (code) =>
          waitingFor('Approve "${e.label}" on ${k.name}', code),
    );
    if (r.json['shown_on_phone'] == true) {
      stdout.writeln('Shown on ${k.name} (phone-only entry).');
      return Exit.ok;
    }
    final pt = r.body;
    try {
      switch (sink) {
        case 'stdout':
          stdout.add(pt);
          await stdout.flush();
        case 'clip':
          await copyToClipboard(pt);
        case 'type':
          await typeKeys(pt);
        case 'out':
          writeSecretFile(c['out'] as String, pt, force: c['force'] == true);
          stderr.writeln('Wrote ${c['out']} (0600).');
      }
    } finally {
      pt.fillRange(0, pt.length, 0);
    }
    return Exit.ok;
  });
}

Future<int> _show(HostStore store, ArgResults c, String? addrOverride) async {
  final e = store.resolve(_need(c, 'label'));
  final blob = store.readBlob(e.id);
  return _withKeeper(store, addrOverride, (client, k) async {
    await client.request(
      Op.reveal,
      {'entry_id': e.id, 'mode': 'phone', 'reason': ?c['reason']},
      body: blob,
      onMatchCode: (code) =>
          waitingFor('Approve "${e.label}" on ${k.name}', code),
    );
    stdout.writeln('Shown on ${k.name}.');
    return Exit.ok;
  });
}

Future<int> _totp(HostStore store, ArgResults c, String? addrOverride) async {
  final e = store.resolve(_need(c, 'label'));
  if (e.type != SecretType.totp) {
    throw _Usage('"${e.label}" is not a TOTP entry');
  }
  final blob = store.readBlob(e.id);
  return _withKeeper(store, addrOverride, (client, k) async {
    final r = await client.request(
      Op.totp,
      {'entry_id': e.id, 'reason': ?c['reason']},
      body: blob,
      onMatchCode: (code) =>
          waitingFor('Approve "${e.label}" on ${k.name}', code),
    );
    final code = r.json['code'] as String;
    if (c['clip'] == true) {
      stderr.writeln('Valid for ${r.json['valid_for']}s.');
      await copyToClipboard(
        Uint8List.fromList(utf8.encode(code)),
        clearAfter: Duration(seconds: (r.json['valid_for'] as num).toInt()),
      );
    } else {
      stdout.writeln(code);
      stderr.writeln('Valid for ${r.json['valid_for']}s.');
    }
    return Exit.ok;
  });
}

Future<int> _rm(HostStore store, ArgResults c, String? addrOverride) async {
  final e = store.resolve(_need(c, 'label'));
  return _withKeeper(store, addrOverride, (client, k) async {
    try {
      await client.request(
        Op.delete,
        {'entry_id': e.id},
        onMatchCode: (code) =>
            waitingFor('Confirm deleting "${e.label}" on ${k.name}', code),
      );
    } on RpsError catch (err) {
      if (err.code != ErrorCode.unknownEntry || c['local'] != true) rethrow;
      stderr.writeln('Phone did not know it; removing local copy only.');
    }
    store.removeEntry(e.id);
    stdout.writeln('Deleted "${e.label}".');
    return Exit.ok;
  });
}

int _keeperCmd(HostStore store, ArgResults c) {
  final k = store.keeper;
  if (k == null) {
    stderr.writeln('rps: not paired.');
    return Exit.notPaired;
  }
  final addr = c['set-addr'] as String?;
  if (addr != null) {
    parseAddress(addr);
    store.keeper = KeeperInfo(k.name, k.pub, addr);
  }
  final kk = store.keeper!;
  stdout.writeln(
    '${kk.name} at ${kk.address} key ${hexEncode(kk.pub).substring(0, 16)}...',
  );
  return Exit.ok;
}

const _extFor = {
  SecretType.password: 'txt',
  SecretType.totp: 'otpauth.txt',
  SecretType.note: 'txt',
  SecretType.seedPhrase: 'txt',
  SecretType.file: 'bin',
  SecretType.bytes: 'bin',
};

Future<int> _recover(HostStore store, ArgResults c) async {
  final outDir = c['out'] as String? ?? (throw _Usage('missing --out DIR'));
  final String keyText;
  if (c['key-file'] != null) {
    keyText = File(c['key-file'] as String).readAsStringSync();
  } else if (stdin.hasTerminal) {
    keyText = readHidden('Recovery key: ');
  } else {
    keyText = await utf8.decoder.bind(stdin).join();
  }
  final HpkeKeyPair key;
  try {
    key = await HpkeKeyPair.fromPrivate(await decodeRecoveryKey(keyText));
  } on RecoveryException catch (e) {
    throw _Usage(e.message);
  }
  final dir = Directory(outDir);
  if (dir.existsSync() && dir.listSync().isNotEmpty) {
    throw _Usage('$outDir is not empty');
  }
  dir.createSync(recursive: true);
  if (!Platform.isWindows) Process.runSync('chmod', ['700', dir.path]);
  stderr.writeln(
    'Recovery key fingerprint ${await recoveryFingerprint(key.pk)}',
  );
  var ok = 0;
  final failed = <String>[];
  final used = <String>{};
  for (final e in store.index) {
    try {
      final pt = await recoverBlob(store.readBlob(e.id), key);
      var base = e.label.replaceAll(RegExp(r'[^A-Za-z0-9._ -]'), '_').trim();
      if (base.isEmpty || base.startsWith('.')) base = 'entry_$base';
      var name = '$base.${_extFor[e.type]}';
      if (!used.add(name)) {
        name = '$base.${e.id.substring(0, 8)}.${_extFor[e.type]}';
      }
      used.add(name);
      writeSecretFile('${dir.path}/$name', pt);
      pt.fillRange(0, pt.length, 0);
      ok++;
    } catch (err) {
      failed.add('${e.label}: ${err is RecoveryException ? err.message : err}');
    }
  }
  stdout.writeln(
    'Recovered $ok of ${store.index.length} entries into ${dir.path}.',
  );
  for (final f in failed) {
    stdout.writeln('  not recovered: $f');
  }
  return failed.isEmpty ? Exit.ok : Exit.error;
}
