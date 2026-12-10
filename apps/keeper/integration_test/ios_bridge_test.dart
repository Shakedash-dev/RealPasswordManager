// Runs in the app on the iOS simulator (CI) against the real Swift bridge in
// ios/Runner/AppDelegate.swift: enclave-style keys (software keys stand in
// on the simulator, which has no Secure Enclave and no Face ID), AAD
// binding, device-key wrap, files dir, and a whole pair / save / unlock
// through KeeperController with a computer on an in-memory relay.
// Run: flutter test integration_test -d <iPhone simulator>
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:rpm_core/rpm_core.dart';
import 'package:rpm_keeper/keeper_controller.dart';
import 'package:rpm_keeper/platform/android.dart';

import '../test/relay_host.dart';

Uint8List b(String s) => Uint8List.fromList(utf8.encode(s));

class _AutoUi implements KeeperUi {
  KeeperController? c;
  @override
  Future<String?> pickCode(Prompt p, List<String> choices) async =>
      c?.keeper.debugLastCode;
  @override
  Future<bool> confirm(Prompt p) async => true;
  @override
  Future<void> showSecret(Prompt p, Uint8List plaintext) async {}
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final platform = AndroidKeeperPlatform(); // same channels on iOS
  final vault = AndroidKeystoreVault(platform);
  final prompt = Prompt(
    action: PromptAction.reveal,
    label: 'GitHub',
    type: SecretType.password,
    hostName: 'laptop',
  );

  testWidgets('files dir, device key, entry keys with AAD', (t) async {
    await t.runAsync(() async {
      final dir = await platform.filesDir();
      expect(Directory(dir).existsSync(), isTrue);
      expect(dir, contains('Application Support'));

      final secret = b('noise static key, 32 bytes long!');
      final wrapped = await platform.wrapDeviceSecret(secret);
      expect(wrapped, isNot(secret));
      expect(await platform.unwrapDeviceSecret(wrapped), secret);

      final alias = 'rpm_e_${DateTime.now().microsecondsSinceEpoch}';
      expect(await vault.containsKey(alias), isFalse);
      await vault.createKey(alias, AuthLevel.biometric);
      expect(await vault.containsKey(alias), isTrue);
      await expectLater(
        vault.createKey(alias, AuthLevel.biometric),
        throwsA(anything),
      );

      final aad = b('entry-id||1');
      final sealed = await vault.seal(
        alias,
        b('dek-32-bytes-dek-32-bytes-dek-32'),
        aad,
        prompt,
      );
      expect(sealed.length, greaterThan(32));
      expect(
        utf8.decode(await vault.open(alias, sealed, aad, prompt)),
        'dek-32-bytes-dek-32-bytes-dek-32',
      );
      // Another entry's AAD, or a changed byte: refused.
      await expectLater(
        vault.open(alias, sealed, b('entry-id||2'), prompt),
        throwsA(isA<VaultUnwrapFailed>()),
      );
      final bad = Uint8List.fromList(sealed)..[sealed.length - 1] ^= 1;
      await expectLater(
        vault.open(alias, bad, aad, prompt),
        throwsA(isA<VaultUnwrapFailed>()),
      );

      await vault.deleteKey(alias);
      expect(await vault.containsKey(alias), isFalse);
      await expectLater(
        vault.open(alias, sealed, aad, prompt),
        throwsA(anything),
      );
      await expectLater(
        vault.createKey('not-ours', AuthLevel.biometric),
        throwsA(anything),
      );
    });
  });

  testWidgets('pair, save, unlock through the iOS bridge', (t) async {
    await t.runAsync(() async {
      final relay = MemoryRelay();
      final ui = _AutoUi();
      final c = ui.c = KeeperController(
        platform: platform,
        vault: vault,
        ui: ui,
        relayFactory: (_) => relay,
        wakesOnOpen: true,
      );
      await c.init();
      if (c.needsSetup) await c.confirmPhrase(c.newPhrase());
      final (host, client) = await pairController(c, relay, name: 'mac');
      expect(host.keeperPub, c.staticPub);
      final created = await client.createEntry({
        'type': 'password',
        'label': 'GitHub',
      }, body: b('hunter2'));
      final r = await client.revealEntry({
        'entry_id': created.json['entry_id'],
        'mode': 'host',
      }, body: created.body);
      expect(utf8.decode(r.body), 'hunter2');
      final ping = await client.request(Op.ping, {});
      expect(ping.json['wake'], 'open');
      await client.close();
      await c.stop();
    });
  });
}
