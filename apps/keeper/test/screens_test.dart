// Renders the main screens with the real fonts into test/goldens/*.png for
// design review. Run: flutter test --update-goldens test/screens_test.dart
@Tags(['screens'])
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rps_core/rps_core.dart';
import 'package:rps_keeper/keeper_controller.dart';
import 'package:rps_keeper/ui/activity_screen.dart';
import 'package:rps_keeper/ui/approval_screen.dart';
import 'package:rps_keeper/ui/home_screen.dart';
import 'package:rps_keeper/ui/pair_screen.dart';
import 'package:rps_keeper/ui/secret_screen.dart';
import 'package:rps_keeper/ui/theme.dart';

import 'fakes.dart';

Future<void> _font(String family, String path) async {
  final l = FontLoader(family)
    ..addFont(Future.value(ByteData.sublistView(File(path).readAsBytesSync())));
  await l.load();
}

class _Ui implements KeeperUi {
  @override
  Future<bool> confirm(Prompt p) async => true;
  @override
  Future<Uint8List?> inputSecret(Prompt p) async => null;
  @override
  Future<void> showSecret(Prompt p, Uint8List plaintext) async {}
}

const _size = Size(412, 892);

void main() {
  setUpAll(() async {
    await _font('RedHatDisplay', 'assets/fonts/RedHatDisplay.ttf');
    await _font('RedHatText', 'assets/fonts/RedHatText.ttf');
    await _font('RedHatMono', 'assets/fonts/RedHatMono.ttf');
    // flutter_tester lives in <flutter>/bin/cache/artifacts/engine/<os>/.
    var d = File(Platform.resolvedExecutable).parent;
    while (d.path != d.parent.path &&
        !File('${d.path}/artifacts/material_fonts/MaterialIcons-Regular.otf')
            .existsSync()) {
      d = d.parent;
    }
    await _font(
      'MaterialIcons',
      '${d.path}/artifacts/material_fonts/MaterialIcons-Regular.otf',
    );
  });

  Future<void> shot(
    WidgetTester t,
    String name,
    Widget home, {
    Brightness b = Brightness.light,
  }) async {
    // Review artifacts, not regression checks (QR, clocks and keys vary).
    if (!autoUpdateGoldenFiles) {
      markTestSkipped('run with --update-goldens to render screens');
      return;
    }
    t.view.physicalSize = _size * 2;
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: Rps.theme(b),
        home: home,
      ),
    );
    await t.pump(const Duration(milliseconds: 50));
    debugDisableShadows = false; // real shadows in review shots
    await t.pump();
    try {
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('goldens/$name.png'),
      );
    } finally {
      debugDisableShadows = true;
    }
  }

  const reveal = Prompt(
    action: PromptAction.reveal,
    label: 'Chase - checking',
    type: SecretType.password,
    hostName: 'work-laptop',
    hostNote: 'git push to deploy repo',
    matchCode: '47',
  );

  testWidgets('approval', (t) async {
    await shot(
      t,
      'approval',
      const ApprovalScreen(prompt: reveal, timeout: Duration(seconds: 60)),
    );
  });

  testWidgets('approval dark', (t) async {
    await shot(
      t,
      'approval_dark',
      const ApprovalScreen(prompt: reveal, timeout: Duration(seconds: 60)),
      b: Brightness.dark,
    );
  });

  testWidgets('delete', (t) async {
    await shot(
      t,
      'delete',
      const ApprovalScreen(
        prompt: Prompt(
          action: PromptAction.delete,
          label: 'Old router admin',
          type: SecretType.password,
          hostName: 'work-laptop',
          matchCode: '08',
        ),
        timeout: Duration(seconds: 60),
      ),
    );
  });

  testWidgets('seed', (t) async {
    await shot(
      t,
      'seed',
      const SecretScreen(
        prompt: Prompt(
          action: PromptAction.showOnPhone,
          label: 'Hardware wallet',
          type: SecretType.seedPhrase,
          hostName: 'work-laptop',
        ),
        secret: 'abandon ability able about above absent absorb abstract absurd abuse access accident',
      ),
    );
  });

  testWidgets('home + pair + activity', (t) async {
    late KeeperController c;
    final dir = Directory.systemTemp.createTempSync('shots');
    await t.runAsync(() async {
      c = KeeperController(
        platform: FakePlatform(dir.path),
        vault: SoftwareVault(),
        ui: _Ui(),
        port: 0,
        bindAddress: '127.0.0.1',
      );
      await c.init();
      c.lanAddress = '192.168.1.42';
      final offer = await c.startPairing();
      final hk = await NoiseKeyPair.generate();
      final (cl, _) = await RpsClient.pair(
        await _tcp(c.boundPort),
        hostKey: hk,
        keeperPub: offer.keeperPub,
        psk: offer.psk,
        hostName: 'work-laptop',
      );
      for (final (type, label, body) in [
        ('password', 'GitHub', 'x'),
        ('password', 'Chase - checking', 'x'),
        ('totp', 'AWS root', 'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ'),
        ('seed_phrase', 'Hardware wallet', 'a b c'),
        ('file', 'id_ed25519', 'k'),
      ]) {
        await cl.request(Op.create, {
          'type': type,
          'label': label,
        }, body: Uint8List.fromList(body.codeUnits));
      }
      await cl.close();
      await c.flushAudit();
    });
    await shot(
      t,
      'home',
      HomeScreen(controller: c, activePrompt: ValueNotifier(null)),
    );
    await shot(t, 'activity', ActivityScreen(controller: c));
    await t.runAsync(() => c.stop());
  });

  testWidgets(
    'pairing closes only the pair screen, home stays (black-screen bug)',
    (t) async {
      late KeeperController c;
      final dir = Directory.systemTemp.createTempSync('pairpop');
      await t.runAsync(() async {
        c = KeeperController(
          platform: FakePlatform(dir.path),
          vault: SoftwareVault(),
          ui: _Ui(),
          port: 0,
          bindAddress: '127.0.0.1',
        );
        await c.init();
      });
      final nav = GlobalKey<NavigatorState>();
      await t.pumpWidget(
        MaterialApp(
          navigatorKey: nav,
          home: const Scaffold(body: Text('home')),
        ),
      );
      nav.currentState!.push(
        MaterialPageRoute<void>(builder: (_) => PairScreen(controller: c)),
      );
      await t.pump();
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 200)),
      );
      await t.pump();
      final offer = c.keeper.activeOffer!;
      await t.runAsync(() async {
        final (cl, _) = await RpsClient.pair(
          await _tcp(c.boundPort),
          hostKey: await NoiseKeyPair.generate(),
          keeperPub: offer.keeperPub,
          psk: offer.psk,
          hostName: 'laptop',
        );
        // More controller updates right after pairing (state save, audit).
        await cl.request(Op.create, {
          'type': 'password',
          'label': 'x',
        }, body: Uint8List.fromList([1]));
        await cl.close();
        await c.flushAudit();
      });
      for (var i = 0; i < 10; i++) {
        await t.pump(const Duration(milliseconds: 100));
      }
      expect(find.text('home'), findsOneWidget);
      expect(find.byType(PairScreen), findsNothing);
      expect(nav.currentState!.canPop(), isFalse);
      await t.runAsync(() => c.stop());
    },
  );

  testWidgets('pair screen: typed fallback shows address and code', (t) async {
    late KeeperController c;
    final dir = Directory.systemTemp.createTempSync('pairm');
    await t.runAsync(() async {
      c = KeeperController(
        platform: FakePlatform(dir.path),
        vault: SoftwareVault(),
        ui: _Ui(),
        port: 0,
        bindAddress: '127.0.0.1',
      );
      await c.init();
    });
    await t.pumpWidget(MaterialApp(home: PairScreen(controller: c)));
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await t.pump();
    final offer = c.keeper.activeOffer!;
    expect(find.byKey(const Key('pair-code')), findsNothing);
    await t.scrollUntilVisible(
      find.byKey(const Key('pair-manual')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await t.tap(find.byKey(const Key('pair-manual')));
    await t.pump(const Duration(milliseconds: 400));
    expect(find.text(formatPairCode(offer.code)), findsOneWidget);
    expect(find.text(offer.address), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    await t.runAsync(() => c.stop());
  });

  testWidgets('pair', (t) async {
    late KeeperController c;
    final dir = Directory.systemTemp.createTempSync('shots');
    await t.runAsync(() async {
      c = KeeperController(
        platform: FakePlatform(dir.path),
        vault: SoftwareVault(),
        ui: _Ui(),
        port: 0,
        bindAddress: '127.0.0.1',
      );
      await c.init();
    });
    await shot(t, 'pair', PairScreen(controller: c));
    await t.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await t.pump();
    if (autoUpdateGoldenFiles) {
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('goldens/pair.png'),
      );
      await t.tap(find.byKey(const Key('pair-manual')));
      await t.pump(const Duration(milliseconds: 400));
      await t.scrollUntilVisible(
        find.byKey(const Key('pair-code')),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await t.pump(const Duration(milliseconds: 400));
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('goldens/pair_manual.png'),
      );
    }
    await t.pumpWidget(const SizedBox());
    await t.runAsync(() => c.stop());
  });
}

Future<FramedConnection> _tcp(int port) async {
  final s = await Socket.connect('127.0.0.1', port);
  return FramedConnection(s, s.add, close: () async => s.destroy());
}
