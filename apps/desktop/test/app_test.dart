// Drives the real desktop UI against a real (software) phone over a local
// relay. Taps start host work inside the widget zone; settle() lets real
// sockets and timers advance between pumps.
@Timeout(Duration(minutes: 3))
library;

import 'dart:io';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rpm_core/rpm_core.dart';
import 'package:rpm_desktop/controller.dart';
import 'package:rpm_desktop/main.dart';
import 'package:rpm_ui/testing.dart';

import 'rig.dart';

void main() {
  setUpAll(() async {
    await loadRpmFonts();
    // flutter_test answers every HTTP request with 400; the rig's relay is
    // real loopback HTTP.
    HttpOverrides.global = null;
    WidgetController.hitTestWarningShouldBeFatal = true;
  });

  late DesktopController current;

  Future<void> settle(WidgetTester t, [int rounds = 20]) async {
    for (var i = 0; i < rounds; i++) {
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await t.pump(const Duration(milliseconds: 10));
    }
  }

  /// Pumps until [f] finds something, or fails.
  Future<void> until(WidgetTester t, Finder f, {int rounds = 400}) async {
    for (var i = 0; i < rounds && f.evaluate().isEmpty; i++) {
      await settle(t, 1);
    }
    expect(f, findsWidgets);
  }

  Future<(Rig, DesktopController)> app(
    WidgetTester t, {
    bool paired = true,
    List<(String, String)> entries = const [],
  }) async {
    t.view.physicalSize = const Size(1180, 760) * 2;
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    late Rig rig;
    late DesktopController c;
    await t.runAsync(() async {
      rig = await Rig.start();
      c = current = rig.controller('home', false);
      if (paired) await rig.pair(c);
      for (final (label, secret) in entries) {
        final e = await c.add(
          label: label,
          type: SecretType.password,
          secret: bytes(secret),
        );
        if (e == null) throw StateError(c.error!);
      }
    });
    addTearDown(() => t.runAsync(rig.stop));
    await t.pumpWidget(
      RpmDesktopApp(controller: c, themeMode: ThemeMode.light),
    );
    await settle(t);
    return (rig, c);
  }

  /// Sessions close in the background after each answer; let them finish
  /// before the relay goes away.
  Future<void> close(WidgetTester t) async {
    for (var i = 0; i < 300 && !current.host.idle; i++) {
      await settle(t, 1);
    }
    await t.pumpWidget(const SizedBox());
    await settle(t, 2);
  }

  testWidgets('unpaired: pairing screen with the QR, then the list', (t) async {
    final (rig, c) = await app(t, paired: false);
    expect(find.text('Pair your phone'), findsOneWidget);
    await t.enterText(find.byKey(const Key('computer-name')), 'my-laptop');
    await t.tap(find.byKey(const Key('pair-start')));
    await until(t, find.byKey(const Key('pair-qr')));
    final code = t.widget<SelectableText>(find.byKey(const Key('pair-code')));
    // The phone scans it.
    await t.runAsync(
      () => rig.listener.openInvite(
        PairInvite.parse(code.data!, relay: rig.relay.url),
      ),
    );
    await until(t, find.byKey(const Key('new-empty')));
    expect(rig.keeper.state.hosts.values.single.name, 'my-laptop');
    expect(c.paired, isTrue);
    await close(t);
  });

  testWidgets('reveal shows the code the phone shows, then the password', (
    t,
  ) async {
    final (rig, _) = await app(t, entries: [('GitHub', 'gh-Tr0ub4dor&3')]);
    rig.ui.typing = const Duration(milliseconds: 400);
    await t.tap(find.byKey(const Key('entry-GitHub')));
    await t.pump();
    await t.tap(find.byKey(const Key('reveal')));
    await until(t, find.byKey(const Key('waiting-code')));
    final shown = t.widget<Text>(find.byKey(const Key('waiting-code'))).data;
    expect(find.textContaining('phone shows the same code'), findsOneWidget);
    await until(t, find.byKey(const Key('revealed')));
    expect(rig.prompts.last.code, shown, reason: 'phone showed the same');
    expect(
      rig.ui.typed,
      hasLength(1),
      reason: 'only the setup add was typed, not the view',
    );
    expect(find.byKey(const Key('waiting')), findsNothing);
    expect(find.text('gh-Tr0ub4dor&3'), findsOneWidget);

    // Copy while it is on screen: no second phone prompt.
    String? board;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          board = (call.arguments as Map)['text'] as String?;
        } else if (call.method == 'Clipboard.getData') {
          return {'text': board};
        }
        return null;
      },
    );
    final before = rig.prompts.length;
    await t.tap(find.byKey(const Key('copy')));
    await settle(t, 5);
    expect(board, 'gh-Tr0ub4dor&3');
    expect(rig.prompts.length, before);
    expect(find.byKey(const Key('waiting')), findsNothing);

    await t.tap(find.byKey(const Key('hide')));
    await t.pump();
    expect(find.text('gh-Tr0ub4dor&3'), findsNothing);
    await close(t);
  });

  testWidgets('add with the generator, saved through the phone', (t) async {
    final (rig, c) = await app(t);
    await t.tap(find.byKey(const Key('new-empty')));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const Key('add-label')), 'Netflix');
    await t.tap(find.byKey(const Key('add-generate')));
    await t.pump();
    final pw = t
        .widget<TextField>(find.byKey(const Key('add-secret')))
        .controller!
        .text;
    expect(pw.length, 20);
    await t.tap(find.byKey(const Key('add-save')));
    await until(t, find.byKey(const Key('entry-Netflix')));
    await until(t, find.byKey(const Key('entry-title')));
    expect(c.entries.single.label, 'Netflix');
    expect(rig.prompts.last.label, 'Netflix');
    // Round trip: the phone opens what was saved.
    final r = await t.runAsync(() => c.reveal(c.entries.single));
    expect(utf8.decode(r!.plaintext!), pw);
    await close(t);
  });

  testWidgets('add: TOTP secret is checked before the phone is asked', (
    t,
  ) async {
    final (rig, _) = await app(t);
    await t.tap(find.byKey(const Key('new-empty')));
    await t.pumpAndSettle();
    await t.tap(
      find.descendant(
        of: find.byType(SegmentedButton<SecretType>),
        matching: find.text('2FA code'),
      ),
    );
    await t.pump();
    await t.enterText(find.byKey(const Key('add-label')), 'AWS');
    await t.enterText(find.byKey(const Key('add-secret')), 'not a seed!!');
    await t.tap(find.byKey(const Key('add-save')));
    await settle(t, 5);
    expect(find.byKey(const Key('add-error')), findsOneWidget);
    expect(rig.prompts, isEmpty);
    await close(t);
  });

  testWidgets('phone denies: error toast, overlay gone', (t) async {
    final (rig, _) = await app(t, entries: [('GitHub', 'gh-pw')]);
    rig.approve = false;
    await t.tap(find.byKey(const Key('entry-GitHub')));
    await t.pump();
    await t.tap(find.byKey(const Key('reveal')));
    await until(t, find.byType(SnackBar));
    expect(find.byKey(const Key('waiting')), findsNothing);
    expect(find.byKey(const Key('revealed')), findsNothing);
    await close(t);
  });

  testWidgets('search and delete', (t) async {
    final (_, c) = await app(
      t,
      entries: [('GitHub', 'a'), ('Chase', 'b'), ('Router', 'c')],
    );
    await t.enterText(find.byKey(const Key('search')), 'chA');
    await t.pump();
    expect(find.byKey(const Key('entry-Chase')), findsOneWidget);
    expect(find.byKey(const Key('entry-GitHub')), findsNothing);
    await t.tap(find.byKey(const Key('entry-Chase')));
    await t.pump();
    await t.tap(find.byKey(const Key('delete')));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('confirm-delete')));
    await until(t, find.text('Deleted "Chase".'));
    expect(c.entries.map((e) => e.label), ['GitHub', 'Router']);
    await close(t);
  });

  testWidgets('backup banner opens recovery settings', (t) async {
    await app(t, entries: [('GitHub', 'a')]);
    expect(find.byKey(const Key('banner')), findsOneWidget);
    await t.tap(find.byKey(const Key('banner')));
    await t.pump();
    expect(find.text('Recovery & backup'), findsOneWidget);
    expect(find.byKey(const Key('backup')), findsOneWidget);
    await close(t);
  });
}
