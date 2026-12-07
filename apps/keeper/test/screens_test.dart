// Renders the main screens with the real fonts into test/goldens/*.png for
// design review. Run: flutter test --update-goldens test/screens_test.dart
@Tags(['screens'])
library;

import 'dart:async';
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
import 'relay_host.dart';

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
      final relay = MemoryRelay();
      c = KeeperController(
        platform: FakePlatform(dir.path),
        vault: SoftwareVault(),
        ui: _Ui(),
        relayFactory: (_) => relay,
      );
      await c.init();
      final (_, cl) = await pairController(c, relay, name: 'work-laptop');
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

  // Camera stand-in: a button that "reads" whatever QR is in [qr].
  ScannerBuilder fakeScanner(ValueNotifier<String?> qr) =>
      (context, onCode) => Container(
        color: Rps.night,
        alignment: Alignment.center,
        child: TextButton(
          key: const Key('fake-scan'),
          onPressed: () => onCode(qr.value ?? ''),
          child: const Text('scan'),
        ),
      );

  /// Lets work started inside the widget zone (taps) and outside it (the
  /// host, real timers) both advance.
  Future<void> settle(WidgetTester t, [int rounds = 20]) async {
    for (var i = 0; i < rounds; i++) {
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await t.pump(const Duration(milliseconds: 10));
    }
  }

  /// Awaits [f], started outside the widget zone, while pumping: the keeper
  /// half may be running in the widget zone (subscribed from a tap).
  Future<T> drive<T>(WidgetTester t, Future<T> Function() f) async {
    T? out;
    Object? err;
    var done = false;
    await t.runAsync(() async {
      unawaited(
        f().then<void>(
          (v) {
            out = v;
            done = true;
          },
          onError: (Object e) {
            err = e;
            done = true;
          },
        ),
      );
    });
    for (var i = 0; i < 500 && !done; i++) {
      await settle(t, 1);
    }
    if (err != null) throw err!;
    if (!done) throw TimeoutException('drive');
    return out as T;
  }

  Future<(KeeperController, MemoryRelay)> controller(
    WidgetTester t,
    String name,
  ) async {
    t.view.physicalSize = const Size(1200, 3000); // 400x1000, phone-shaped
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    late KeeperController c;
    final relay = MemoryRelay();
    final dir = Directory.systemTemp.createTempSync(name);
    await t.runAsync(() async {
      c = KeeperController(
        platform: FakePlatform(dir.path),
        vault: SoftwareVault(),
        ui: _Ui(),
        relayFactory: (_) => relay,
      );
      await c.init();
    });
    return (c, relay);
  }

  testWidgets('scan pairs and closes only the pair screen (black-screen bug)', (
    t,
  ) async {
    final (c, relay) = await controller(t, 'pairpop');
    final qr = ValueNotifier<String?>(null);
    final nav = GlobalKey<NavigatorState>();
    await t.pumpWidget(
      MaterialApp(
        navigatorKey: nav,
        home: const Scaffold(body: Text('home')),
      ),
    );
    nav.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => PairScreen(controller: c, scanner: fakeScanner(qr)),
      ),
    );
    await t.pumpAndSettle();
    final host = await HostSide.create(relay);
    late Future<RpsClient> paired;
    await t.runAsync(() async {
      paired = host.pair((code) async {
        qr.value = code;
      }, name: 'laptop');
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await t.tap(find.byKey(const Key('fake-scan')));
    await settle(t);
    await drive(t, () async {
      final cl = await paired;
      // More controller updates right after pairing (state save, audit).
      await cl.request(Op.create, {
        'type': 'password',
        'label': 'x',
      }, body: Uint8List.fromList([1]));
      await cl.close();
    });
    await t.runAsync(() => c.flushAudit());
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(c.hosts.single.name, 'laptop');
    expect(find.text('home'), findsOneWidget);
    expect(find.byType(PairScreen), findsNothing);
    expect(nav.currentState!.canPop(), isFalse);
    await t.runAsync(() => c.stop());
  });

  testWidgets('pair screen: typed code, bad code shows an error', (t) async {
    final (c, _) = await controller(t, 'pairm');
    final qr = ValueNotifier<String?>('hello');
    await t.pumpWidget(
      MaterialApp(
        home: PairScreen(controller: c, scanner: fakeScanner(qr)),
      ),
    );
    await t.pump();
    await t.enterText(find.byKey(const Key('pair-code-input')), 'abc');
    await t.tap(find.byKey(const Key('pair-code-submit')));
    await settle(t);
    expect(find.byKey(const Key('pair-error')), findsOneWidget);
    expect(find.byKey(const Key('pair-waiting')), findsNothing);

    // A non-RPS QR (some other code in view) also just shows an error.
    await t.tap(find.byKey(const Key('fake-scan')));
    await settle(t);
    expect(find.byKey(const Key('pair-error')), findsOneWidget);

    // A valid typed code: waiting state, keeper listening on the invite.
    final code = formatPairCode(PairInvite.generate().code);
    await t.enterText(find.byKey(const Key('pair-code-input')), code);
    await t.tap(find.byKey(const Key('pair-code-submit')));
    await settle(t);
    expect(find.byKey(const Key('pair-waiting')), findsOneWidget);
    expect(find.byKey(const Key('pair-error')), findsNothing);
    expect(c.keeper.activeOffer, isNotNull);
    await t.pumpWidget(const SizedBox());
    expect(c.keeper.activeOffer, isNull, reason: 'leaving cancels pairing');
    await t.runAsync(() => c.stop());
  });

  testWidgets('pair', (t) async {
    final (c, _) = await controller(t, 'shots');
    await shot(
      t,
      'pair',
      PairScreen(controller: c, scanner: fakeScanner(ValueNotifier(null))),
    );
    await t.pumpWidget(const SizedBox());
    await t.runAsync(() => c.stop());
  });
}
