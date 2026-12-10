// Runs inside the real desktop app on each OS (CI: Linux, Windows, macOS):
// the OS keyring holds the computer key (inside the macOS sandbox too), and
// pairing, saving, unlocking and the clipboard work against a software phone
// on a loopback relay. Run: flutter test integration_test -d <os>
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:rpm_core/rpm_core.dart';
import 'package:rpm_desktop/main.dart';
import 'package:rpm_desktop/secret_clipboard.dart';
import 'package:rpm_host/rpm_host.dart';

import '../test/rig.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('pair, save, unlock, copy on this OS', (t) async {
    late Rig rig;
    await t.runAsync(() async => rig = await Rig.start());
    final home = Directory('${rig.tmp.path}/home');
    final stash = KeyStash.detect(home);
    if (Platform.isMacOS) expect(stash, isA<MacKeychainStash>());
    if (Platform.isWindows) expect(stash, isA<DpapiStash>());
    final c = rig.controller('home', true, stash);

    await t.pumpWidget(RpmDesktopApp(controller: c));
    await t.pump();

    await t.runAsync(() async {
      await rig.pair(c);
      final e = await c.add(
        label: 'GitHub',
        type: SecretType.password,
        secret: bytes('hunter2-ü'),
      );
      expect(e, isNotNull, reason: c.error);
      final r = await c.reveal(e!);
      expect(utf8.decode(r!.plaintext!), 'hunter2-ü');
      expect(rig.prompts.map((p) => p.label), ['GitHub', 'GitHub']);

      final hostJson = File('${home.path}/host.json').readAsStringSync();
      if (stash != null) {
        expect(hostJson, isNot(contains('priv')));
        expect(c.host.store.keyLocation, 'keyring:${stash.name}');
      }

      // The app's clipboard: copied, then cleared because it is still ours.
      final clip = SecretClipboard(clearAfter: const Duration(seconds: 1));
      await clip.copy('hunter2-ü');
      expect((await Clipboard.getData('text/plain'))?.text, 'hunter2-ü');
      await Future<void>.delayed(const Duration(seconds: 2));
      expect((await Clipboard.getData('text/plain'))?.text ?? '', isEmpty);
    });
    await t.pump();
    expect(find.text('GitHub'), findsWidgets);

    await t.runAsync(() async {
      await c.host.dispose();
      await rig.stop();
    });
  });
}
