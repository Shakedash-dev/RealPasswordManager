// Renders the main screens with the real fonts into test/goldens/*.png for
// design review. Run: flutter test --update-goldens test/screens_test.dart
@Tags(['screens'])
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rpm_ui/rpm_ui.dart';
import 'package:rpm_ui/testing.dart';
import 'package:rpm_core/rpm_core.dart';
import 'package:rpm_keeper/keeper_controller.dart';
import 'package:rpm_keeper/ui/activity_screen.dart';
import 'package:rpm_keeper/ui/approval_screen.dart';
import 'package:rpm_keeper/ui/home_screen.dart';
import 'package:rpm_keeper/ui/pair_screen.dart';
import 'package:rpm_keeper/ui/phrase_screen.dart';
import 'package:rpm_keeper/ui/secret_screen.dart';

import 'fakes.dart';
import 'relay_host.dart';

class _Ui implements KeeperUi {
  /// The "user" reads the code off the computer.
  KeeperController? c;
  @override
  Future<String?> pickCode(Prompt p, List<String> choices) async =>
      c?.keeper.debugLastCode;
  @override
  Future<bool> confirm(Prompt p) async => true;
  @override
  Future<void> showSecret(Prompt p, Uint8List plaintext) async {}
}

const _size = Size(412, 892);

void main() {
  setUpAll(loadRpmFonts);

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
        theme: Rpm.theme(b),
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

  final reveal = Prompt(
    action: PromptAction.reveal,
    label: 'Chase - checking',
    type: SecretType.password,
    hostName: 'work-laptop',
    hostNote: 'git push to deploy repo',
  );

  testWidgets('approval', (t) async {
    await shot(
      t,
      'approval',
      ApprovalScreen(prompt: reveal, timeout: Duration(seconds: 60)),
    );
  });

  testWidgets('number pick', (t) async {
    await shot(
      t,
      'code_pick',
      CodePickScreen(
        prompt: reveal,
        choices: const ['37', '05', '81'],
        timeout: Duration(seconds: 60),
      ),
    );
  });

  testWidgets('approval dark', (t) async {
    await shot(
      t,
      'approval_dark',
      ApprovalScreen(prompt: reveal, timeout: Duration(seconds: 60)),
      b: Brightness.dark,
    );
  });

  testWidgets('delete', (t) async {
    await shot(
      t,
      'delete',
      ApprovalScreen(
        prompt: Prompt(
          action: PromptAction.delete,
          label: 'Old router admin',
          type: SecretType.password,
          hostName: 'work-laptop',
        ),
        timeout: Duration(seconds: 60),
      ),
    );
  });

  testWidgets('seed', (t) async {
    await shot(
      t,
      'seed',
      SecretScreen(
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
      (c.ui as _Ui).c = c;
      await c.init();
      await c.confirmPhrase(c.newPhrase());
      final (_, cl) = await pairController(c, relay, name: 'work-laptop');
      for (final (type, label, body) in [
        ('password', 'GitHub', 'x'),
        ('password', 'Chase - checking', 'x'),
        ('totp', 'AWS root', 'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ'),
        ('seed_phrase', 'Hardware wallet', 'a b c'),
        ('file', 'id_ed25519', 'k'),
      ]) {
        await cl.createEntry({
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

    // A copy of the computer's files was used: blocked, told to re-pair.
    final h = c.keeper.state.hosts.values.single;
    h.cloned = true;
    t.view.physicalSize = _size * 2;
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        theme: Rpm.theme(Brightness.light),
        home: HomeScreen(controller: c, activePrompt: ValueNotifier(null)),
      ),
    );
    await t.pump();
    await t.scrollUntilVisible(find.byKey(const Key('host-work-laptop')), 200);
    expect(
      find.textContaining('Blocked: its key was used from a copy'),
      findsOneWidget,
    );
    await shot(
      t,
      'home_blocked',
      HomeScreen(controller: c, activePrompt: ValueNotifier(null)),
    );
    await t.runAsync(() => c.stop());
  });

  testWidgets('screen-off setup card: shown until both are allowed', (t) async {
    late KeeperController c;
    final plat = FakePlatform(Directory.systemTemp.createTempSync('so').path)
      ..batteryExempt = false
      ..fullScreen = false;
    await t.runAsync(() async {
      c = KeeperController(
        platform: plat,
        vault: SoftwareVault(),
        ui: _Ui(),
        relayFactory: (_) => MemoryRelay(),
      );
      await c.init();
      await c.confirmPhrase(c.newPhrase());
      await c.checkBackground();
    });
    t.view.physicalSize = _size * 2;
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        theme: Rpm.theme(Brightness.light),
        home: HomeScreen(controller: c, activePrompt: ValueNotifier(null)),
      ),
    );
    await t.pump();
    expect(find.byKey(const Key('screen-off-setup')), findsOneWidget);
    await t.tap(find.byKey(const Key('fix-battery')));
    await t.tap(find.byKey(const Key('fix-full-screen')));
    expect(plat.settingsOpened, ['battery', 'full_screen']);
    // Back from Settings with both granted.
    plat
      ..batteryExempt = true
      ..fullScreen = true;
    await t.runAsync(c.checkBackground);
    await t.pump();
    expect(find.byKey(const Key('screen-off-setup')), findsNothing);
    await t.tap(find.byKey(const Key('hide-status-notification')));
    expect(plat.settingsOpened.last, 'status');
    await t.runAsync(() => c.stop());
  });

  // Camera stand-in: a button that "reads" whatever QR is in [qr].
  ScannerBuilder fakeScanner(ValueNotifier<String?> qr) =>
      (context, onCode) => Container(
        color: Rpm.night,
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
    String name, {
    bool phrase = true,
  }) async {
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
      (c.ui as _Ui).c = c;
      await c.init();
      if (phrase) await c.confirmPhrase(c.newPhrase());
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
    late Future<RpmClient> paired;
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
      await cl.createEntry({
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

    // A non-RPM QR (some other code in view) also just shows an error.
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

  testWidgets('first run: only setup until the phrase is written and checked', (
    t,
  ) async {
    final (c, _) = await controller(t, 'setup', phrase: false);
    await t.pumpWidget(
      MaterialApp(
        home: HomeScreen(controller: c, activePrompt: ValueNotifier(null)),
      ),
    );
    await settle(t, 2);
    expect(find.byType(SetupScreen), findsOneWidget);
    expect(find.byKey(const Key('pair')), findsNothing);
    await t.tap(find.byKey(const Key('setup-create')));
    await settle(t);
    // Copy: the flow blanks its list when it finishes.
    final shown = t.widget<PhraseShowScreen>(find.byType(PhraseShowScreen));
    final words = [...shown.words];
    expect(words, hasLength(24));
    // A phrase may repeat a word (BIP39 allows it): count every occurrence.
    expect(
      find.text(words.last),
      findsNWidgets(words.where((w) => w == words.last).length),
    );
    expect(
      (c.platform as FakePlatform).secure,
      isNull,
      reason: 'screenshots allowed',
    );
    await t.tap(find.byKey(const Key('phrase-written')));
    await settle(t, 2);
    final asked = [
      for (var i = 1; i <= 24; i++)
        if (find.byKey(Key('confirm-word-$i')).evaluate().isNotEmpty) i,
    ];
    expect(asked, hasLength(3));
    for (final i in asked) {
      await t.enterText(find.byKey(Key('confirm-word-$i')), words[i - 1]);
    }
    await t.pump();
    await t.tap(find.byKey(const Key('phrase-confirm')));
    await settle(t);
    await t.pumpAndSettle();
    expect(shown.words.every((w) => w.isEmpty), isTrue, reason: 'blanked');
    expect(c.needsSetup, isFalse);
    expect(find.byType(SetupScreen), findsNothing);
    expect(find.byKey(const Key('pair')), findsOneWidget);
    // The phrase it keeps the public key of is the one that was shown.
    final k = await t.runAsync(
      () async => (await RecoveryPhrase.parse(words.join(' '))).keyPair(),
    );
    expect(c.keeper.state.recoveryPub, k!.pk);
    await t.runAsync(() => c.stop());
  });

  testWidgets('first run restore: typo shows an error, then banner', (t) async {
    final (c, _) = await controller(t, 'restore', phrase: false);
    final words = await t.runAsync(() => RecoveryPhrase.generate().words());
    await t.pumpWidget(
      MaterialApp(
        home: HomeScreen(controller: c, activePrompt: ValueNotifier(null)),
      ),
    );
    await settle(t, 2);
    await t.tap(find.byKey(const Key('setup-restore')));
    await settle(t);
    final submit = find.byKey(const Key('restore-submit'));
    await t.enterText(
      find.byKey(const Key('restore-words')),
      'abandon ability',
    );
    await t.pump();
    expect(find.text('2 / 24 words'), findsOneWidget);
    expect(t.widget<FilledButton>(submit).onPressed, isNull);
    final typo = [...words!]..[3] = 'abandonn';
    await t.enterText(find.byKey(const Key('restore-words')), typo.join(' '));
    await t.pump();
    await t.tap(submit);
    await settle(t);
    expect(find.textContaining('abandonn'), findsWidgets);
    expect(c.needsSetup, isTrue);
    await t.enterText(find.byKey(const Key('restore-words')), words.join(' '));
    await t.pump();
    await t.tap(submit);
    await settle(t);
    await t.pumpAndSettle();
    expect(c.restoring, isTrue);
    expect(find.byType(PhraseRestoreScreen), findsNothing);
    expect(find.byKey(const Key('restore-banner')), findsOneWidget);
    await t.tap(find.byKey(const Key('restore-finish')));
    await settle(t, 2);
    expect(c.restoring, isFalse);
    expect(find.byKey(const Key('restore-banner')), findsNothing);
    await t.runAsync(() => c.stop());
  });

  testWidgets('setup', (t) async {
    final (c, _) = await controller(t, 'shots', phrase: false);
    await shot(t, 'setup', SetupScreen(controller: c));
    await t.pumpWidget(const SizedBox());
    await t.runAsync(() => c.stop());
  });

  testWidgets('phrase', (t) async {
    final words = await t.runAsync(
      () async =>
          (await RecoveryPhrase.fromEntropy(List.filled(32, 7))).words(),
    );
    await shot(t, 'phrase', PhraseShowScreen(words: words!));
  });

  testWidgets('restore approval', (t) async {
    await shot(
      t,
      'restore_approval',
      ApprovalScreen(
        prompt: Prompt(
          action: PromptAction.restore,
          label: 'GitHub',
          type: SecretType.password,
          hostName: 'new-laptop',
        ),
        timeout: Duration(seconds: 60),
      ),
    );
  });
}
