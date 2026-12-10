import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/args.dart';
import 'package:qr/qr.dart';
import 'package:rpm_core/io.dart';
import 'package:rpm_core/rpm_core.dart';

import 'host.dart';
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
realpm - secrets stay encrypted on this computer; your phone decrypts one at a time.

Usage: realpm [--relay URL] <command> [options]

  pair [--name N]      Show a QR code; scan it with RPM Keeper on the phone (once)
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
  restore-backup <file>  New computer: load a backup, then `realpm pair`
  restore              New phone restored from its recovery phrase: move every
                         entry onto it (approve each on the phone)
  add-recovery         Cover entries made before the phone had a recovery phrase

Phone and computer talk through an untrusted relay (end-to-end encrypted),
so they do not need to be on the same network.

Environment: RPM_HOME (store dir), RPM_RELAY (relay URL)
''';

/// Entry point. Returns the process exit code.
Future<int> runRpm(
  List<String> argv, {
  Map<String, String>? environment,
}) async {
  final env = environment ?? Platform.environment;
  final ArgResults a;
  try {
    a = _parser().parse(argv);
  } on FormatException catch (e) {
    stderr.writeln('realpm: ${e.message}\n\n$_usage');
    return Exit.usage;
  }
  final cmd = a.command;
  if (a['help'] == true || cmd == null) {
    stdout.write(_usage);
    return cmd == null && a['help'] != true ? Exit.usage : Exit.ok;
  }
  final store = HostStore.fromEnv(env);
  final host = RpmHost(
    store,
    addr: (a['addr'] as String?) ?? env['RPM_KEEPER_ADDR'],
    relay: (a['relay'] as String?) ?? env['RPM_RELAY'],
    handshake: Duration(
      milliseconds: int.tryParse(env['RPM_HANDSHAKE_MS'] ?? '') ?? 15000,
    ),
    openWait: Duration(
      milliseconds: int.tryParse(env['RPM_OPEN_WAIT_MS'] ?? '') ?? 80000,
    ),
    onOpenApp: (phone) =>
        stderr.writeln('Open RPM on $phone to answer (waiting for it)...'),
  );
  try {
    switch (cmd.name) {
      case 'pair':
        return await _pair(host, cmd);
      case 'ping':
        final st = await host.ping();
        stdout.writeln('${st.name} reachable (protocol v${st.version})');
        stdout.writeln(
          st.recovery == null
              ? 'Recovery phrase: not set up yet (finish setup on the phone)'
              : 'Recovery phrase: set up (fingerprint ${st.recovery})',
        );
        if (st.restoring) {
          stdout.writeln('Phone is waiting for `realpm restore`.');
        }
        return Exit.ok;
      case 'ls':
        return _ls(store, cmd);
      case 'add':
        return await _add(host, cmd);
      case 'get':
        return await _get(host, cmd);
      case 'show':
        return await _show(host, cmd);
      case 'totp':
        return await _totp(host, cmd);
      case 'rm':
        return await _rm(host, cmd);
      case 'keeper':
        return _keeperCmd(store, cmd);
      case 'backup':
        return _backup(store, cmd);
      case 'restore-backup':
        return _restoreBackup(store, cmd);
      case 'add-recovery':
        return await _addRecovery(host);
      case 'restore':
        return await _restore(host);
    }
    return Exit.usage;
  } on _Usage catch (e) {
    stderr.writeln('realpm: ${e.message}');
    return Exit.usage;
  } on HostException catch (e) {
    switch (e.kind) {
      case HostError.notPaired:
        stderr.writeln('realpm: ${e.message}');
        return Exit.notPaired;
      case HostError.invalid:
        stderr.writeln('realpm: ${e.message}');
        return Exit.usage;
      default:
        stderr.writeln(red('realpm: ${e.message}'));
        return Exit.error;
    }
  } on _Fail catch (e) {
    stderr.writeln(red('realpm: ${e.message}'));
    return Exit.error;
  } on RpmError catch (e) {
    stderr.writeln(red('realpm: ${explainRpmError(e)}'));
    return e.code == ErrorCode.denied ? Exit.denied : Exit.error;
  } on StoreException catch (e) {
    stderr.writeln('realpm: $e');
    return Exit.error;
  } on SinkException catch (e) {
    stderr.writeln('realpm: $e');
    return Exit.error;
  } on SocketException catch (e) {
    stderr.writeln(
      'realpm: no connection (${e.message}). Check this computer\'s internet '
      'connection.',
    );
    return Exit.network;
  } on RelayException catch (e) {
    stderr.writeln('realpm: relay: ${e.message}');
    return Exit.network;
  } on FramingException {
    stderr.writeln(
      'realpm: the phone closed the connection. If you removed this '
      'computer on the phone, pair again.',
    );
    return Exit.network;
  } on TimeoutException {
    stderr.writeln('realpm: timed out waiting for the phone.');
    return Exit.network;
  } on NoiseException {
    stderr.writeln('realpm: secure handshake failed (wrong phone key?).');
    return Exit.network;
  } finally {
    await host.drain();
  }
}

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

Future<int> _pair(RpmHost host, ArgResults c) async {
  if (c.rest.isNotEmpty) {
    throw _Usage(
      'pairing changed: run `realpm pair` and scan the QR it shows with the phone',
    );
  }
  final p = await host.pair(name: c['name'] as String?);
  stdout.writeln(terminalQr(p.qr));
  stdout.writeln(
    'On the phone: RPM Keeper > Pair computer, and scan this.\n'
    'No camera? Type the code instead:  ${bold(p.code)}',
  );
  if (p.relayUrl != defaultRelay) stdout.writeln('Relay: ${p.relayUrl}');
  stdout.writeln(dim('Works once, for 2 minutes. Waiting for the phone...'));
  await stdout.flush();
  final phone = await p.done;
  stdout.writeln('Paired with $phone.');
  return Exit.ok;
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
    stdout.writeln('No entries. Add one with `realpm add <label>`.');
    return Exit.ok;
  }
  for (final e in entries) {
    final extra = [
      if (e.release == Release.phoneOnly) 'phone-only',
      if (store.recoveryWrapOf(e) == null) 'NO RECOVERY (realpm add-recovery)',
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

Future<int> _add(RpmHost host, ArgResults c) async {
  final label = _need(c, 'label');
  final type = typeFromWire(c['type']);
  if (host.store.index.any(
    (e) => e.label.toLowerCase() == label.toLowerCase(),
  )) {
    throw _Usage('an entry named "$label" already exists');
  }
  final secret = await _readSecret(c, type);
  if (secret.isEmpty) throw _Usage('empty secret');
  final e = await host.add(
    label: label,
    type: type,
    secret: secret,
    url: c['url'] as String?,
    tags: c['tag'] as List<String>,
    phoneOnly: c['phone-only'] == true,
    reason: c['reason'] as String?,
    onMatchCode: (code) => waitingFor('Approve on ${host.phone!.name}', code),
  );
  stdout.writeln('Saved "$label" (${e.id.substring(0, 8)}).');
  // stderr: keeps `realpm add` output on stdout scriptable.
  stderr.writeln(
    'Not in a backup yet. If this computer is lost, so is this entry: '
    '`realpm backup <file>`.',
  );
  return Exit.ok;
}

MatchCode _approve(RpmHost host, IndexEntry e) =>
    (code) => waitingFor('Approve "${e.label}" on ${host.phone!.name}', code);

Future<int> _get(RpmHost host, ArgResults c) async {
  final e = host.store.resolve(_need(c, 'label'));
  final sinks = ['stdout', 'clip', 'type'].where((s) => c[s] == true).toList();
  if (c['out'] != null) sinks.add('out');
  if (sinks.length > 1) {
    throw _Usage('choose one of --stdout, --clip, --type, --out');
  }
  if (e.type == SecretType.totp) {
    throw _Usage('"${e.label}" is a TOTP seed; use `realpm totp`');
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
  final r = await host.reveal(
    e,
    reason: c['reason'] as String?,
    onMatchCode: _approve(host, e),
  );
  final pt = r.plaintext;
  if (pt == null) {
    stdout.writeln('Shown on ${r.phoneName} (phone-only entry).');
    return Exit.ok;
  }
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
}

/// `realpm show`: decrypted here and shown in the terminal (alternate screen,
/// cleared after Enter or 30 s, so it stays out of scrollback).
/// `--show-on-phone`: the phone displays it and sends nothing. TOTP seeds and
/// phone-only entries always go to the phone.
Future<int> _show(RpmHost host, ArgResults c) async {
  final e = host.store.resolve(_need(c, 'label'));
  final onPhone = c['show-on-phone'] == true;
  if (!onPhone && e.type == SecretType.totp) {
    stderr.writeln(
      'The seed of "${e.label}" never leaves the phone; showing it there. '
      '(For a code: realpm totp ${e.label})',
    );
  } else if (!onPhone && e.release == Release.phoneOnly) {
    stderr.writeln(
      '"${e.label}" is phone-only; it will be shown on the phone.',
    );
  } else if (!onPhone && !_isText(e.type)) {
    throw _Usage(
      '"${e.label}" is a ${typeToWire(e.type)}; use `realpm get --out FILE` '
      'or `realpm show --show-on-phone`',
    );
  }
  final r = await host.reveal(
    e,
    onPhone: onPhone,
    reason: c['reason'] as String?,
    onMatchCode: _approve(host, e),
  );
  final pt = r.plaintext;
  if (pt == null) {
    stdout.writeln('Shown on ${r.phoneName}.');
    return Exit.ok;
  }
  try {
    await showInTerminal(e.label, pt);
  } finally {
    pt.fillRange(0, pt.length, 0);
  }
  return Exit.ok;
}

/// How long `realpm show` leaves a secret on screen.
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

Future<int> _totp(RpmHost host, ArgResults c) async {
  final e = host.store.resolve(_need(c, 'label'));
  if (e.type != SecretType.totp) {
    throw _Usage('"${e.label}" is not a TOTP entry');
  }
  final t = await host.totp(
    e,
    reason: c['reason'] as String?,
    onMatchCode: _approve(host, e),
  );
  if (c['clip'] == true) {
    stderr.writeln('Valid for ${t.validFor}s.');
    await copyToClipboard(
      Uint8List.fromList(utf8.encode(t.code)),
      clearAfter: Duration(seconds: t.validFor),
    );
  } else {
    stdout.writeln(t.code);
    stderr.writeln('Valid for ${t.validFor}s.');
  }
  return Exit.ok;
}

Future<int> _rm(RpmHost host, ArgResults c) async {
  final e = host.store.resolve(_need(c, 'label'));
  final onPhone = await host.delete(
    e,
    localIfUnknown: c['local'] == true,
    onMatchCode: (code) => waitingFor(
      'Confirm deleting "${e.label}" on ${host.phone!.name}',
      code,
    ),
  );
  if (!onPhone) {
    stderr.writeln('Phone did not know it; removing local copy only.');
  }
  stdout.writeln('Deleted "${e.label}".');
  return Exit.ok;
}

int _keeperCmd(HostStore store, ArgResults c) {
  final k = store.keeper;
  if (k == null) {
    stderr.writeln('realpm: not paired.');
    return Exit.notPaired;
  }
  stdout.writeln(
    '${k.name}  key ${hexEncode(k.pub).substring(0, 16)}...\n'
    '${k.viaRelay ? 'relay ${k.relay}' : 'direct ${k.address} (old pairing: run `realpm pair` again)'}',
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
      '${open.map((e) => e.label).join(', ')}. Run `realpm add-recovery`.',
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
    'Next: `realpm pair` and scan the QR with your phone. On the phone, remove '
    'the old computer from the list.',
  );
  return Exit.ok;
}

Future<int> _addRecovery(RpmHost host) async {
  final done = await host.addRecovery(
    onStart: (n, phone) => stdout.writeln(
      '$n entries to cover. Approve each on $phone '
      '(the phone keeps the key; only a wrap for the phrase comes back).',
    ),
    onMatchCode: (e, code) => _approve(host, e)(code),
    onWait: (s) => stderr.writeln('Phone asks to slow down; waiting ${s}s...'),
    onCovered: (e) => stdout.writeln('  covered: ${e.label}'),
  );
  if (done.isEmpty) {
    stdout.writeln('Every entry is covered by the recovery phrase.');
  } else {
    stdout.writeln('Done. Run `realpm backup <file>` to save the new state.');
  }
  return Exit.ok;
}

Future<int> _restore(RpmHost host) async {
  final skipped = <String>[];
  final res = await host.restore(
    onStart: (n, phone) =>
        stdout.writeln('Moving $n entries onto $phone. Approve each there.'),
    onMatchCode: (e, code) => _approve(host, e)(code),
    onEntry: (e, o) {
      switch (o) {
        case RestoreOutcome.restored:
          stdout.writeln('  restored: ${e.label}');
        case RestoreOutcome.alreadyThere:
          stdout.writeln('  already there: ${e.label}');
        case RestoreOutcome.notCovered:
          skipped.add('${e.label} (not covered by the recovery phrase)');
        case RestoreOutcome.otherPhrase:
          skipped.add('${e.label} (wrapped to a different recovery phrase)');
      }
    },
  );
  final moved = res.values.where((o) => o == RestoreOutcome.restored).length;
  stdout.writeln('Restored $moved of ${res.length}.');
  for (final s in skipped) {
    stdout.writeln('  not restored: $s');
  }
  if (skipped.isEmpty) stdout.writeln('Tap Finish on the phone.');
  return skipped.isEmpty ? Exit.ok : Exit.error;
}
