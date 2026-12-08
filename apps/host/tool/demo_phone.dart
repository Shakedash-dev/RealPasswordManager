// Development only: a simulated phone for trying the desktop app or the CLI
// without a real one. Starts a local fake relay and an in-memory keeper that
// approves every request after a short delay, pairs the store in RPM_HOME,
// and optionally adds sample secrets. NOT a security boundary: keys live in
// this process's memory.
//
//   RPM_HOME=/tmp/rpm-demo dart run tool/demo_phone.dart [--samples]
//
// Keep it running while you use `realpm` or the desktop app with the same
// RPM_HOME.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:rpm_core/io.dart';
import 'package:rpm_core/rpm_core.dart';
import 'package:rpm_host/rpm_host.dart';

late final Keeper _keeper;

class _Ui implements KeeperUi {
  /// The simulated user reads the code off the computer and types it.
  @override
  Future<String?> enterCode(Prompt p, {required int attempt}) async =>
      _keeper.debugLastCode;
  @override
  Future<bool> confirm(Prompt p) async => true;
  @override
  Future<void> showSecret(Prompt p, Uint8List plaintext) async =>
      stdout.writeln('[phone shows] ${p.label}: ${utf8.decode(plaintext)}');
}

Future<void> main(List<String> args) async {
  final home = Platform.environment['RPM_HOME'];
  if (home == null) {
    stderr.writeln('Set RPM_HOME to a throwaway folder.');
    exit(64);
  }
  final delay = Duration(
    milliseconds:
        int.tryParse(Platform.environment['DEMO_DELAY_MS'] ?? '') ?? 1500,
  );
  final relay = await FakeNtfyServer.start(maxBody: 1 << 20);
  final keeper = _keeper = Keeper(
    name: 'Pixel 8 (simulated)',
    staticKey: await NoiseKeyPair.generate(),
    vault: SoftwareVault(
      approve: (p) async {
        stdout.writeln('[phone prompt] ${p.title}');
        await Future<void>.delayed(delay);
        return true;
      },
    ),
    ui: _Ui(),
    limits: const KeeperLimits(promptsPerHostPerMinute: 1000),
  );
  final phrase = RecoveryPhrase.generate();
  await keeper.setRecoveryKey((await phrase.keyPair()).pk);
  final listener = RelayKeeperListener(NtfyRelay(relay.url), keeper);
  await listener.start();

  final host = RpmHost(HostStore(Directory(home)));
  final p = await host.pair(name: Platform.localHostname, relayUrl: relay.url);
  await listener.openInvite(PairInvite(p.invite.code, relay: relay.url));
  stdout.writeln('Paired: ${await p.done}');

  if (args.contains('--samples')) {
    final samples = [
      ('GitHub', SecretType.password, 'gh-Tr0ub4dor&3', 'github.com', ['work']),
      (
        'Chase checking',
        SecretType.password,
        'correct horse battery',
        'chase.com',
        ['banking'],
      ),
      (
        'AWS root',
        SecretType.totp,
        'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ',
        null,
        ['work'],
      ),
      (
        'Router admin',
        SecretType.password,
        'admin-2391',
        '192.168.1.1',
        <String>[],
      ),
      (
        'Recovery codes',
        SecretType.note,
        'a1b2-c3d4\ne5f6-g7h8',
        null,
        <String>[],
      ),
      (
        'Ledger',
        SecretType.seedPhrase,
        'abandon ability able about above absent',
        null,
        <String>[],
      ),
    ];
    for (final (label, type, secret, url, tags) in samples) {
      await host.add(
        label: label,
        type: type,
        secret: Uint8List.fromList(utf8.encode(secret)),
        url: url,
        tags: tags,
        phoneOnly: type == SecretType.seedPhrase,
      );
      stdout.writeln('Added $label');
    }
  }
  stdout.writeln('READY. Relay ${relay.url}. Ctrl-C to stop.');
  await ProcessSignal.sigint.watch().first;
  await listener.stop();
  await relay.close();
  exit(0);
}
