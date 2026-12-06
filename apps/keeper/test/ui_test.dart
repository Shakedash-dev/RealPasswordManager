import 'dart:convert';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rps_core/rps_core.dart';
import 'package:rps_keeper/ui/approval_screen.dart';
import 'package:rps_keeper/ui/recovery_screen.dart';
import 'package:rps_keeper/ui/secret_screen.dart';
import 'package:rps_keeper/ui/ui_bridge.dart';

import 'fakes.dart';

const _p = Prompt(
  action: PromptAction.reveal,
  label: 'Bank',
  type: SecretType.password,
  hostName: 'work-laptop',
  hostNote: 'Send "Gmail" please',
);

Widget _app(GlobalKey<NavigatorState> nav) => MaterialApp(
  navigatorKey: nav,
  home: const Scaffold(body: Text('home')),
);

void main() {
  testWidgets(
    'approval shows registry label as title; host note boxed as unverified',
    (t) async {
      await t.pumpWidget(
        MaterialApp(
          home: ApprovalScreen(
            prompt: _p,
            timeout: const Duration(seconds: 60),
          ),
        ),
      );
      expect(find.text('Send to computer'), findsOneWidget);
      final tag = find.byKey(const Key('tag-label'));
      expect(t.widget<Text>(tag).data, 'Bank');
      expect(find.text('Requested by work-laptop'), findsOneWidget);
      expect(
        find.bySemanticsLabel('Send "Bank" to work-laptop'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('match-code')), findsNothing);
      final note = find.byKey(const Key('untrusted-note'));
      expect(note, findsOneWidget);
      expect(
        find.descendant(of: note, matching: find.text('"Send "Gmail" please"')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: note,
          matching: find.textContaining('not verified'),
        ),
        findsOneWidget,
      );
      // Gmail appears only inside the untrusted box.
      expect(find.textContaining('Gmail'), findsOneWidget);
    },
  );

  testWidgets(
    'confirm: approve + biometric = true; deny = false; biometric fail = false',
    (t) async {
      final nav = GlobalKey<NavigatorState>();
      final plat = FakePlatform('/tmp');
      final ui = AppKeeperUi(nav, plat);
      await t.pumpWidget(_app(nav));

      var f = ui.confirm(_p);
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('approve')));
      await t.pumpAndSettle();
      expect(await f, isTrue);
      expect(plat.authPrompts, hasLength(1));

      f = ui.confirm(_p);
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('deny')));
      await t.pumpAndSettle();
      expect(await f, isFalse);
      expect(plat.authPrompts, hasLength(1), reason: 'no biometric after deny');

      plat.authAnswer = false;
      f = ui.confirm(_p);
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('approve')));
      await t.pumpAndSettle();
      expect(await f, isFalse);
    },
  );

  testWidgets('approval auto-denies on timeout', (t) async {
    final nav = GlobalKey<NavigatorState>();
    final ui = AppKeeperUi(
      nav,
      FakePlatform('/tmp'),
      timeout: const Duration(seconds: 5),
    );
    await t.pumpWidget(_app(nav));
    final f = ui.confirm(_p);
    await t.pumpAndSettle();
    await t.pump(const Duration(seconds: 6));
    await t.pumpAndSettle();
    expect(await f, isFalse);
  });

  testWidgets('app not brought to front: deny without UI', (t) async {
    final nav = GlobalKey<NavigatorState>();
    final plat = FakePlatform('/tmp')..frontAnswer = false;
    final ui = AppKeeperUi(nav, plat);
    await t.pumpWidget(_app(nav));
    expect(await ui.confirm(_p), isFalse);
    expect(await ui.inputSecret(_p), isNull);
  });

  testWidgets(
    'showSecret: secure window on while shown, off after; seed as grid',
    (t) async {
      final nav = GlobalKey<NavigatorState>();
      final plat = FakePlatform('/tmp');
      final ui = AppKeeperUi(nav, plat);
      await t.pumpWidget(_app(nav));
      const seed = Prompt(
        action: PromptAction.showOnPhone,
        label: 'Wallet',
        type: SecretType.seedPhrase,
        hostName: 'lap',
      );
      final words = List.generate(12, (i) => 'w$i').join(' ');
      final buf = Uint8List.fromList(utf8.encode(words));
      final f = ui.showSecret(seed, buf);
      await t.pumpAndSettle();
      expect(plat.secure, isTrue);
      expect(find.byKey(const Key('seed-grid')), findsOneWidget);
      expect(find.textContaining('w0', findRichText: true), findsOneWidget);
      expect(find.textContaining('w3', findRichText: true), findsOneWidget);
      await t.tap(find.byKey(const Key('done')));
      await t.pumpAndSettle();
      await f;
      expect(plat.secureLog, [true, false]);
    },
  );

  testWidgets('secret screen hides itself after its timer', (t) async {
    final nav = GlobalKey<NavigatorState>();
    await t.pumpWidget(_app(nav));
    nav.currentState!.push(
      MaterialPageRoute(
        builder: (_) => const SecretScreen(
          prompt: _p,
          secret: 'pw',
          visibleFor: Duration(seconds: 3),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.byKey(const Key('secret-text')), findsOneWidget);
    await t.pump(const Duration(seconds: 4));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('secret-text')), findsNothing);
    expect(find.text('home'), findsOneWidget);
  });

  testWidgets('inputSecret returns typed text; cancel returns null', (t) async {
    final nav = GlobalKey<NavigatorState>();
    final plat = FakePlatform('/tmp');
    final ui = AppKeeperUi(nav, plat);
    await t.pumpWidget(_app(nav));
    var f = ui.inputSecret(_p);
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const Key('secret-input')), 'typed');
    await t.tap(find.byKey(const Key('save')));
    await t.pumpAndSettle();
    expect(utf8.decode((await f)!), 'typed');
    f = ui.inputSecret(_p);
    await t.pumpAndSettle();
    await t.tap(find.byIcon(Icons.close));
    await t.pumpAndSettle();
    expect(await f, isNull);
    expect(plat.secureLog, [true, false, true, false]);
  });

  testWidgets('recovery key screen requires typing the last group back', (
    t,
  ) async {
    var result = false;
    const key = 'AAAA-BBBB-CCCD';
    await t.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (ctx) {
            return TextButton(
              onPressed: () async {
                result =
                    await Navigator.of(ctx).push<bool>(
                      MaterialPageRoute(
                        builder: (_) => const RecoveryKeyShow(keyText: key),
                      ),
                    ) ??
                    false;
              },
              child: const Text('go'),
            );
          },
        ),
      ),
    );
    await t.tap(find.text('go'));
    await t.pumpAndSettle();
    expect(find.text('3. CCCD'), findsOneWidget);
    final save = find.byKey(const Key('recovery-save'));
    expect(t.widget<FilledButton>(save).onPressed, isNull);
    await t.enterText(find.byKey(const Key('recovery-confirm')), 'cccx');
    await t.pump();
    expect(t.widget<FilledButton>(save).onPressed, isNull);
    await t.enterText(find.byKey(const Key('recovery-confirm')), 'cccd');
    await t.pump();
    await t.tap(save);
    await t.pumpAndSettle();
    expect(result, isTrue);
  });

  testWidgets('double tap on Approve closes only the prompt', (t) async {
    final nav = GlobalKey<NavigatorState>();
    await t.pumpWidget(_app(nav));
    final f = nav.currentState!.push<bool>(
      MaterialPageRoute(
        builder: (_) =>
            const ApprovalScreen(prompt: _p, timeout: Duration(seconds: 60)),
        fullscreenDialog: true,
      ),
    );
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('approve')));
    await t.pump(const Duration(milliseconds: 16));
    await t.tap(find.byKey(const Key('approve')), warnIfMissed: false);
    await t.pumpAndSettle();
    expect(await f, isTrue);
    expect(find.text('home'), findsOneWidget);
    expect(nav.currentState!.canPop(), isFalse);
  });
}
