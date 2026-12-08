import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/args.dart';
import 'package:qr/qr.dart';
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
    ..addOption('relay', help: 'Relay URL (default https://ntfy.sh)')
    ..addOption('addr', hide: true, help: 'Direct TCP host:port (development)');
  p.addCommand('pair')
    ..addOption('name', help: 'Name the phone shows for this computer')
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
  p.addCommand('show')
    ..addFlag(
      'show-on-phone',
      negatable: false,
      help: 'Show it on the phone screen instead; nothing is sent back',
    )
    ..addOption('reason');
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
  p.addCommand('keeper');
  p.addCommand('backup').addFlag('force', negatable: false);
  p.addCommand('restore-backup');
  p.addCommand('add-recovery');
  p.addCommand('restore');
  return p;
}

const _usage = '''
rps - secrets stay encrypted on this computer; your phone decrypts one at a time.

Usage: rps [--relay URL] <command> [options]

  pair [--name N]      Show a QR code; scan it with RPS Keeper on the phone (once)
  ping                 Check the phone is reachable
  ls [--json]          List labels (never secrets)
  add <label>          Store a secret (prompted, --stdin or --file F); encrypted here
                         -t password|totp|note|seed_phrase|file|bytes  --url U --tag T --phone-only
  get <label>          Release a secret: --stdout | --clip | --type | --out FILE  [--reason R]
                         default: --clip on a terminal, --stdout when piped
  show <label>         Display the secret here (cleared after 30 s); --show-on-phone
  totp <label>         Get the current code (the seed never leaves the phone) [--clip]
  rm <label>           Delete on the phone (confirm there) and locally
  keeper               Show the paired phone and relay

Backup and recovery (needs the phone OR its recovery phrase, AND this computer OR a backup):
  backup <file>        Write all entries (encrypted) to a file; keep it somewhere safe
  restore-backup <file>  New computer: load a backup, then `rps pair`
  restore              New phone restored from its recovery phrase: move every
                         entry onto it (approve each on the phone)
  add-recovery         Cover entries made before the phone had a recovery phrase

Phone and computer talk through an untrusted relay (end-to-end encrypted),
so they do not need to be on the same network.

Environment: RPS_HOME (store dir), RPS_RELAY (relay URL)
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
  final addrOverride = _Net(
    addr: (a['addr'] as String?) ?? env['RPS_KEEPER_ADDR'],
    relay: (a['relay'] as String?) ?? env['RPS_RELAY'],
    handshake: Duration(
      milliseconds: int.tryParse(env['RPS_HANDSHAKE_MS'] ?? '') ?? 15000,
    ),
  );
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
                ? 'Recovery phrase: not set up yet (finish setup on the phone)'
                : 'Recovery phrase: set up (fingerprint $rec)',
          );
          if (r.json['restoring'] == true) {
            stdout.writeln('Phone is waiting for `rps restore`.');
          }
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
      case 'backup':
        return _backup(store, cmd);
      case 'restore-backup':
        return _restoreBackup(store, cmd);
      case 'add-recovery':
        return await _addRecovery(store, addrOverride);
      case 'restore':
        return await _restore(store, addrOverride);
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
      'rps: no connection (${e.message}). Check this computer\'s internet '
      'connection.',
    );
    return Exit.network;
  } on RelayException catch (e) {
    stderr.writeln('rps: relay: ${e.message}');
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

/// How to reach the keeper: relay by default, direct TCP for development.
class _Net {
  final String? addr;
  final String? relay;

  /// How long to wait for the phone's handshake reply, per attempt.
  final Duration handshake;
  const _Net({
    this.addr,
    this.relay,
    this.handshake = const Duration(seconds: 15),
  });
}

Future<int> _withKeeper(
  HostStore store,
  _Net net,
  Future<int> Function(RpsClient, KeeperInfo) f,
) async {
  final k = store.keeper;
  if (k == null || (!k.viaRelay && k.address == null && net.addr == null)) {
    stderr.writeln(
      'rps: not paired. Run `rps pair` and scan the QR with the phone.',
    );
    return Exit.notPaired;
  }
  if (!k.viaRelay && net.addr == null) {
    stderr.writeln(
      'rps: this pairing is from an older version (direct Wi-Fi). '
      'Run `rps pair` again to switch to the relay.',
    );
    return Exit.notPaired;
  }
  final (hostKey, _) = await store.hostIdentity();
  final RpsClient c;
  NtfyRelay? relay;
  if (net.addr != null) {
    final (h, p) = parseAddress(net.addr!);
    c = await RpsClient.connect(
      await connectTcp(h, p),
      hostKey: hostKey,
      keeperPub: k.pub,
    );
  } else {
    relay = NtfyRelay(net.relay ?? k.relay!);
    c = await _connectRelay(relay, k, hostKey, net.handshake);
  }
  try {
    return await f(c, k);
  } finally {
    await c.close();
    relay?.close();
  }
}

/// One retry with a fresh session: the public relay keeps no copies, so a
/// message sent while the phone was reconnecting is simply gone.
Future<RpsClient> _connectRelay(
  NtfyRelay relay,
  KeeperInfo k,
  NoiseKeyPair hostKey,
  Duration handshake,
) async {
  for (var attempt = 0; ; attempt++) {
    try {
      return await RpsClient.connect(
        await relayConnect(relay, outTopic: k.h2k!, inTopic: k.k2h!),
        hostKey: hostKey,
        keeperPub: k.pub,
        timeout: handshake,
      );
    } on TimeoutException {
      if (attempt >= 1) {
        throw _Fail(
          'the phone did not answer. Is RPS Keeper running and online? '
          '(It needs internet access; any network works. If its status '
          'line says the relay refused a reply, the relay hit a limit.)',
        );
      }
    } on FramingException {
      if (attempt >= 1) rethrow;
    }
  }
}

Future<int> _pair(HostStore store, ArgResults c, _Net net) async {
  final (hostKey, savedName) = await store.hostIdentity(
    defaultName: c['name'] as String?,
  );
  var name = savedName;
  if (c['name'] != null && c['name'] != savedName) {
    name = c['name'] as String;
    await store.setHostName(name);
  }
  if (c.rest.isNotEmpty) {
    throw _Usage(
      'pairing changed: run `rps pair` and scan the QR it shows with the phone',
    );
  }
  final relayUrl = net.relay ?? defaultRelay;
  final relay = NtfyRelay(relayUrl);
  final invite = PairInvite.generate(relay: relayUrl);
  final waiter = await InviteWaiter.open(relay, invite);
  try {
    stdout.writeln(terminalQr(invite.toQr()));
    stdout.writeln(
      'On the phone: RPS Keeper > Pair computer, and scan this.\n'
      'No camera? Type the code instead:  ${bold(formatPairCode(invite.code))}',
    );
    if (relayUrl != defaultRelay) stdout.writeln('Relay: $relayUrl');
    stdout.writeln(dim('Works once, for 2 minutes. Waiting for the phone...'));
    await stdout.flush();

    final h2k = randomRelayTopic(), k2h = randomRelayTopic();
    final keys = StreamIterator(waiter.keeperKeys);
    final deadline = DateTime.now().add(pairingTtl);
    while (true) {
      final left = deadline.difference(DateTime.now());
      if (left.isNegative ||
          !await keys.moveNext().timeout(left, onTimeout: () => false)) {
        throw _Fail('no phone scanned the code within 2 minutes.');
      }
      final pub = keys.current;
      try {
        final (client, r) = await RpsClient.pair(
          await relayConnect(
            relay,
            outTopic: waiter.outTopic,
            inTopic: waiter.inTopic,
          ),
          hostKey: hostKey,
          keeperPub: pub,
          psk: await invite.psk(),
          hostName: name,
          helloExtra: {
            'relay': {'h2k': h2k, 'k2h': k2h},
          },
          onMatchCode: (m) => waitingFor('Confirm "$name" on the phone', m),
        );
        await client.close();
        final keeperName = '${r.json['name'] ?? 'phone'}';
        store.keeper = KeeperInfo(
          keeperName,
          pub,
          relay: relayUrl,
          h2k: h2k,
          k2h: k2h,
        );
        stdout.writeln('Paired with $keeperName.');
        return Exit.ok;
      } on RpsError {
        rethrow; // declined on the phone
      } catch (_) {
        // Not our phone (wrong key or a stray message): keep waiting.
      }
    }
  } finally {
    await waiter.close();
    relay.close();
  }
}

/// QR for the terminal, two modules per character row. Forces black on
/// white with ANSI colours so it scans on dark and light themes.
String terminalQr(String data) {
  final q = QrCode(
    payload: QrPayload.fromString(data),
    errorCorrectLevel: QrErrorCorrectLevel.medium,
  );
  final img = QrImage(q);
  final n = img.moduleCount;
  const pad = 2;
  bool dark(int y, int x) =>
      y >= 0 && x >= 0 && y < n && x < n && img.isDark(y, x);
  final color =
      stdout.hasTerminal &&
      stdout.supportsAnsiEscapes &&
      !Platform.environment.containsKey('NO_COLOR');
  final sb = StringBuffer();
  for (var y = -pad; y < n + pad; y += 2) {
    if (color) sb.write('\x1b[30;47m');
    for (var x = -pad; x < n + pad; x++) {
      final t = dark(y, x), b = dark(y + 1, x);
      if (color) {
        sb.write(
          t && b
              ? '█'
              : t
              ? '▀'
              : b
              ? '▄'
              : ' ',
        );
      } else {
        // No colours: assume light text on a dark background, so draw the
        // light modules.
        sb.write(
          !t && !b
              ? '█'
              : !t
              ? '▀'
              : !b
              ? '▄'
              : ' ',
        );
      }
    }
    if (color) sb.write('\x1b[0m');
    sb.writeln();
  }
  return sb.toString();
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
      if (store.recoveryWrapOf(e) == null) 'NO RECOVERY (rps add-recovery)',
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

Future<Uint8List> _readSecret(ArgResults c, SecretType type) async {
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

Future<int> _add(HostStore store, ArgResults c, _Net addrOverride) async {
  final label = _need(c, 'label');
  final type = typeFromWire(c['type']);
  if (store.index.any((e) => e.label.toLowerCase() == label.toLowerCase())) {
    throw _Usage('an entry named "$label" already exists');
  }
  final secret = await _readSecret(c, type);
  if (secret.isEmpty) throw _Usage('empty secret');
  return _withKeeper(store, addrOverride, (client, k) async {
    final RpsMessage r;
    try {
      // Encrypted on this computer; the phone only wraps the key.
      r = await client.createEntry(
        {
          'type': typeToWire(type),
          'label': label,
          if (c['phone-only'] == true) 'release': 'phone_only',
          'reason': ?c['reason'],
        },
        body: secret,
        onMatchCode: (code) => waitingFor('Approve on ${k.name}', code),
      );
    } finally {
      secret.fillRange(0, secret.length, 0);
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
    // stderr: keeps `rps add` output on stdout scriptable.
    stderr.writeln(
      'Not in a backup yet. If this computer is lost, so is this entry: '
      '`rps backup <file>`.',
    );
    return Exit.ok;
  });
}

Future<int> _get(HostStore store, ArgResults c, _Net addrOverride) async {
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
    final r = await client.revealEntry(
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

/// `rps show`: the phone decrypts and sends the plaintext back, and it is
/// shown in the terminal (alternate screen, cleared after Enter or 30 s, so
/// it stays out of scrollback). `--show-on-phone`: the phone displays it and
/// sends nothing. TOTP seeds and phone-only entries always go to the phone.
Future<int> _show(HostStore store, ArgResults c, _Net addrOverride) async {
  final e = store.resolve(_need(c, 'label'));
  var onPhone = c['show-on-phone'] == true;
  if (!onPhone && e.type == SecretType.totp) {
    stderr.writeln(
      'The seed of "${e.label}" never leaves the phone; showing it there. '
      '(For a code: rps totp ${e.label})',
    );
    onPhone = true;
  }
  if (!onPhone && e.release == Release.phoneOnly) {
    stderr.writeln(
      '"${e.label}" is phone-only; it will be shown on the phone.',
    );
    onPhone = true;
  }
  if (!onPhone && !_isText(e.type)) {
    throw _Usage(
      '"${e.label}" is a ${typeToWire(e.type)}; use `rps get --out FILE` '
      'or `rps show --show-on-phone`',
    );
  }
  final blob = store.readBlob(e.id);
  return _withKeeper(store, addrOverride, (client, k) async {
    final r = await client.revealEntry(
      {
        'entry_id': e.id,
        'mode': onPhone ? 'phone' : 'host',
        'reason': ?c['reason'],
      },
      body: blob,
      onMatchCode: (code) =>
          waitingFor('Approve "${e.label}" on ${k.name}', code),
    );
    if (onPhone || r.json['shown_on_phone'] == true) {
      stdout.writeln('Shown on ${k.name}.');
      return Exit.ok;
    }
    final pt = r.body;
    try {
      await showInTerminal(e.label, pt);
    } finally {
      pt.fillRange(0, pt.length, 0);
    }
    return Exit.ok;
  });
}

/// How long `rps show` leaves a secret on screen.
Duration showFor = const Duration(seconds: 30);

/// On a terminal: draws the secret on the alternate screen and clears it on
/// Enter, Ctrl-C or after [showFor], so it is not left in scrollback. Not a
/// terminal (pipe): writes it plainly, like `get --stdout`.
Future<void> showInTerminal(String label, List<int> secret) async {
  if (!stdout.hasTerminal) {
    stdout.add(secret);
    stdout.writeln();
    await stdout.flush();
    return;
  }
  const enterAlt = '\x1b[?1049h\x1b[H\x1b[2J', leaveAlt = '\x1b[2J\x1b[?1049l';
  stdout.write(enterAlt);
  stdout.writeln('$label\n');
  stdout.add(secret);
  stdout.writeln(
    '\n\nPress Enter to clear (clears by itself in ${showFor.inSeconds} s).',
  );
  await stdout.flush();
  final done = Completer<void>();
  final sigint = ProcessSignal.sigint.watch().listen((_) {
    if (!done.isCompleted) done.complete();
  });
  StreamSubscription<List<int>>? input;
  if (stdin.hasTerminal) {
    input = stdin.listen(
      (_) {
        if (!done.isCompleted) done.complete();
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
    );
  }
  await done.future.timeout(showFor, onTimeout: () {});
  await input?.cancel();
  await sigint.cancel();
  stdout.write(leaveAlt);
  await stdout.flush();
}

Future<int> _totp(HostStore store, ArgResults c, _Net addrOverride) async {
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

Future<int> _rm(HostStore store, ArgResults c, _Net addrOverride) async {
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
  stdout.writeln(
    '${k.name}  key ${hexEncode(k.pub).substring(0, 16)}...\n'
    '${k.viaRelay ? 'relay ${k.relay}' : 'direct ${k.address} (old pairing: run `rps pair` again)'}',
  );
  return Exit.ok;
}

int _backup(HostStore store, ArgResults c) {
  final path = _need(c, 'file');
  final f = File(path);
  if (f.existsSync() && c['force'] != true) {
    throw _Usage('$path exists (--force to overwrite)');
  }
  final n = store.writeBackup(f);
  stdout.writeln('Wrote $n entries to $path (0600).');
  stdout.writeln(
    'Everything secret in it is encrypted: it is useless without your phone '
    'or your recovery phrase. Labels, URLs and tags are readable.\n'
    'Keep it apart from the recovery phrase.',
  );
  final open = store.index.where((e) => store.recoveryWrapOf(e) == null);
  if (open.isNotEmpty) {
    stdout.writeln(
      'Not covered by the recovery phrase (lost if the phone is lost): '
      '${open.map((e) => e.label).join(', ')}. Run `rps add-recovery`.',
    );
  }
  return Exit.ok;
}

int _restoreBackup(HostStore store, ArgResults c) {
  final path = _need(c, 'file');
  final f = File(path);
  if (!f.existsSync()) throw _Usage('no such file: $path');
  final n = store.restoreBackup(f);
  stdout.writeln('Restored $n entries.');
  stdout.writeln(
    'Next: `rps pair` and scan the QR with your phone. On the phone, remove '
    'the old computer from the list.',
  );
  return Exit.ok;
}

/// Runs [f]; when the phone says to slow down, waits and tries again.
Future<T> _patient<T>(Future<T> Function() f) async {
  for (var i = 0; ; i++) {
    try {
      return await f();
    } on RpsError catch (e) {
      if (e.code != ErrorCode.rateLimited || i >= 5) rethrow;
      final s =
          int.tryParse(
            RegExp(r'(\d+)s').firstMatch(e.message)?.group(1) ?? '',
          ) ??
          60;
      stderr.writeln('Phone asks to slow down; waiting ${s}s...');
      await Future<void>.delayed(Duration(seconds: s));
    }
  }
}

Future<int> _addRecovery(HostStore store, _Net addrOverride) async {
  final todo = store.index
      .where((e) => store.recoveryWrapOf(e) == null)
      .toList();
  if (todo.isEmpty) {
    stdout.writeln('Every entry is covered by the recovery phrase.');
    return Exit.ok;
  }
  return _withKeeper(store, addrOverride, (client, k) async {
    stdout.writeln(
      '${todo.length} entries to cover. Approve each on ${k.name} '
      '(the phone keeps the key; only a wrap for the phrase comes back).',
    );
    for (final e in todo) {
      final blob = store.readBlob(e.id);
      final (_, n) = parseBlobHeader(blob);
      final r = await _patient(
        () => client.request(
          Op.addRecovery,
          {'entry_id': e.id},
          body: Uint8List.sublistView(blob, 0, n),
          onMatchCode: (code) =>
              waitingFor('Approve "${e.label}" on ${k.name}', code),
        ),
      );
      store.updateEntry(e.withRecoveryWrap(r.body));
      stdout.writeln('  covered: ${e.label}');
    }
    stdout.writeln('Done. Run `rps backup <file>` to save the new state.');
    return Exit.ok;
  });
}

Future<int> _restore(HostStore store, _Net addrOverride) async {
  final entries = store.index;
  if (entries.isEmpty) {
    throw _Usage(
      'no entries here; on a new computer `rps restore-backup` first',
    );
  }
  return _withKeeper(store, addrOverride, (client, k) async {
    final ping = await client.request(Op.ping, {});
    if (ping.json['restoring'] != true) {
      throw _Fail(
        '${k.name} is not restoring. On the new phone choose "Restore with '
        'recovery phrase" and type the 24 words, then run this again.',
      );
    }
    stdout.writeln(
      'Moving ${entries.length} entries onto ${k.name}. Approve each there.',
    );
    var moved = 0;
    final skipped = <String>[];
    for (final e in entries) {
      final wrap = store.recoveryWrapOf(e);
      if (wrap == null) {
        skipped.add('${e.label} (not covered by the recovery phrase)');
        continue;
      }
      try {
        await client.request(
          Op.restore,
          {
            'entry_id': e.id,
            'label': e.label,
            'type': typeToWire(e.type),
            if (e.release == Release.phoneOnly) 'release': 'phone_only',
          },
          body: wrap,
          onMatchCode: (code) =>
              waitingFor('Approve "${e.label}" on ${k.name}', code),
        );
        moved++;
        stdout.writeln('  restored: ${e.label}');
      } on RpsError catch (err) {
        if (err.message == 'exists') {
          stdout.writeln('  already there: ${e.label}');
        } else if (err.code == ErrorCode.mismatch) {
          skipped.add('${e.label} (wrapped to a different recovery phrase)');
        } else {
          rethrow;
        }
      }
    }
    stdout.writeln('Restored $moved of ${entries.length}.');
    for (final s in skipped) {
      stdout.writeln('  not restored: $s');
    }
    if (skipped.isEmpty) {
      stdout.writeln('Tap Finish on the phone.');
    }
    return skipped.isEmpty ? Exit.ok : Exit.error;
  });
}
