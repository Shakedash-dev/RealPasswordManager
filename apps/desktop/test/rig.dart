// A real phone stand-in for desktop tests: rpm_core Keeper + SoftwareVault
// behind a local ntfy-compatible relay, the same pieces the `realpm` e2e tests
// use. The desktop controller talks to it over loopback HTTP.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:rpm_core/io.dart';
import 'package:rpm_core/rpm_core.dart';
import 'package:rpm_desktop/controller.dart';
import 'package:rpm_host/rpm_host.dart';

class RigUi implements KeeperUi {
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

  /// How long the simulated user takes to type the code.
  Duration typing = Duration.zero;
  @override
  Future<String?> pickCode(Prompt p, List<String> choices) async {
    if (typing > Duration.zero) await Future<void>.delayed(typing);
    final c = codeSource?.call();
    if (c != null) picked.add(c);
    return c;
  }
}

class Rig {
  final Directory tmp;
  final FakeNtfyServer relay;
  late Keeper keeper;
  late RelayKeeperListener listener;
  late RecoveryPhrase phrase;
  final ui = RigUi();
  final prompts = <Prompt>[];

  /// The phone's answer to the next prompts.
  bool approve = true;

  /// Prompts for this label are denied.
  String? denyLabel;

  Rig._(this.tmp, this.relay);

  static Future<Rig> start() async {
    final tmp = await Directory.systemTemp.createTemp('rpm_desktop');
    final relay = await FakeNtfyServer.start(maxBody: 1 << 20);
    final r = Rig._(tmp, relay);
    r.ui.codeSource = () => r.keeper.debugLastCode;
    r.phrase = RecoveryPhrase.generate();
    await r.newPhone('Pixel');
    await r.keeper.setRecoveryKey((await r.phrase.keyPair()).pk);
    return r;
  }

  SoftwareVault _vault() => SoftwareVault(
    approve: (p) async {
      prompts.add(p);
      // The user compares the code and touches the sensor.
      if (ui.typing > Duration.zero) await Future<void>.delayed(ui.typing);
      return approve && p.label != denyLabel;
    },
  );

  /// A fresh phone; [restoring] types the recovery phrase on it.
  Future<void> newPhone(String name, {bool restoring = false}) async {
    if (restoring) await listener.stop();
    keeper = Keeper(
      name: name,
      staticKey: await NoiseKeyPair.generate(),
      vault: _vault(),
      ui: ui,
      limits: const KeeperLimits(promptsPerHostPerMinute: 1000),
    );
    if (restoring) {
      final typed = await RecoveryPhrase.parse(
        (await phrase.words()).join(' '),
      );
      await keeper.beginRestore(await typed.keyPair());
    }
    listener = RelayKeeperListener(NtfyRelay(relay.url), keeper);
    await listener.start();
  }

  /// A controller on a new store in [name] under the rig's temp folder.
  /// [persistent] as in the app; widget tests turn it off because their
  /// fake-time zone does not see a connection opened outside it.
  DesktopController controller([
    String name = 'home',
    bool persistent = true,
    KeyStash? stash,
  ]) => DesktopController(
    RpmHost(
      HostStore(Directory("${tmp.path}/$name"), stash: stash),
      relay: relay.url,
      persistent: persistent,
    ),
  );

  /// Pairs [c] with the current phone, as the QR scan would.
  Future<void> pair(DesktopController c, {String name = 'laptop'}) async {
    final p = (await c.startPairing(name))!;
    final scanned = PairInvite(p.invite.code, relay: relay.url);
    await listener.openInvite(scanned);
    final phone = await c.finishPairing(p);
    if (phone == null) throw StateError('pairing failed: ${c.error}');
  }

  Future<void> stop() async {
    await listener.stop();
    await relay.close();
    await tmp.delete(recursive: true);
  }
}

Uint8List bytes(String s) => Uint8List.fromList(utf8.encode(s));
