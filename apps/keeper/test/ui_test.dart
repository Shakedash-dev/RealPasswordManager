import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rpm_core/rpm_core.dart';
import 'package:rpm_keeper/ui/approval_screen.dart';
import 'package:rpm_keeper/ui/phrase_screen.dart';
import 'package:rpm_keeper/ui/secret_screen.dart';
import 'package:rpm_keeper/ui/ui_bridge.dart';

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
      expect(find.text('Unlock on computer'), findsOneWidget);
      final tag = find.byKey(const Key('tag-label'));
      expect(t.widget<Text>(tag).data, 'Bank');
      expect(
        t.widget<Text>(find.byKey(const Key('approval-host'))).data,
        'work-laptop',
      );
      expect(find.byKey(const Key('countdown')), findsOneWidget);
      expect(
        find.bySemanticsLabel('Unlock "Bank" on work-laptop'),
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

  testWidgets('enterCode: typed digits come back; cancel = null', (t) async {
    final nav = GlobalKey<NavigatorState>();
    final plat = FakePlatform('/tmp');
    final ui = AppKeeperUi(nav, plat);
    await t.pumpWidget(_app(nav));

    var f = ui.enterCode(_p, attempt: 1);
    await t.pumpAndSettle();
    expect(find.textContaining('Type the code shown on'), findsOneWidget);
    await t.enterText(find.byKey(const Key('code-input')), '12a3');
    await t.pump();
    final submit = find.byKey(const Key('code-submit'));
    expect(
      t.widget<FilledButton>(submit).onPressed,
      isNull,
      reason: '3 digits',
    );
    await t.enterText(find.byKey(const Key('code-input')), '1234');
    await t.pump();
    await t.tap(submit);
    await t.pumpAndSettle();
    expect(await f, '1234');
    expect(plat.authPrompts, isEmpty, reason: 'fingerprint comes after');

    f = ui.enterCode(_p, attempt: 2);
    await t.pumpAndSettle();
    expect(find.textContaining('Wrong code. 2 tries left.'), findsOneWidget);
    await t.tap(find.byKey(const Key('deny')));
    await t.pumpAndSettle();
    expect(await f, isNull);
  });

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

  testWidgets('phrase screen shows 24 words, then checks 3 of them', (t) async {
    var result = false;
    final words = [for (var i = 1; i <= 24; i++) 'w$i'];
    t.view.physicalSize = const Size(1200, 3000); // phone-shaped
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (ctx) {
            return TextButton(
              onPressed: () async {
                result =
                    await Navigator.of(ctx).push<bool>(
                      MaterialPageRoute(
                        builder: (_) => PhraseShowScreen(
                          words: words,
                          checkPositions: const [2, 10, 24],
                        ),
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
    expect(find.text('w24'), findsOneWidget);
    expect(find.text('24'), findsOneWidget);
    String? copied;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      },
    );
    addTearDown(
      () => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await t.tap(find.byKey(const Key('phrase-copy')));
    await t.pump();
    expect(copied, words.join(' '));
    await t.tap(find.byKey(const Key('phrase-written')));
    await t.pumpAndSettle();
    expect(
      find.text('w24'),
      findsNothing,
      reason: 'words hidden while checking',
    );
    final done = find.byKey(const Key('phrase-confirm'));
    expect(t.widget<FilledButton>(done).onPressed, isNull);
    await t.enterText(find.byKey(const Key('confirm-word-2')), 'w2');
    await t.enterText(find.byKey(const Key('confirm-word-10')), 'W10 ');
    await t.enterText(find.byKey(const Key('confirm-word-24')), 'w23');
    await t.pump();
    expect(t.widget<FilledButton>(done).onPressed, isNull);
    await t.enterText(find.byKey(const Key('confirm-word-24')), 'w24');
    await t.pump();
    await t.tap(done);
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
