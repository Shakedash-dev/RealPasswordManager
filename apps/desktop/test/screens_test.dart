// Renders the main desktop screens with the real fonts into
// test/goldens/*.png for design review (not regression checks: keys, QR
// codes and clocks vary). Run: flutter test --update-goldens test/screens_test.dart
@Timeout(Duration(minutes: 3))
library;

import 'dart:io';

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
    HttpOverrides.global = null;
  });

  Future<void> settle(WidgetTester t, [int rounds = 20]) async {
    for (var i = 0; i < rounds; i++) {
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await t.pump(const Duration(milliseconds: 10));
    }
  }

  for (final dark in [false, true]) {
    final suffix = dark ? '-dark' : '';
    testWidgets('screens$suffix', (t) async {
      if (!autoUpdateGoldenFiles) {
        markTestSkipped('run with --update-goldens to render screens');
        return;
      }
      t.view.physicalSize = const Size(1180, 760) * 2;
      t.view.devicePixelRatio = 2;
      addTearDown(t.view.reset);
      late Rig rig;
      late DesktopController c;
      await t.runAsync(() async {
        rig = await Rig.start();
        c = rig.controller();
        await rig.pair(c, name: 'work-laptop');
        for (final (l, ty, s, url, tags) in [
          (
            'GitHub',
            SecretType.password,
            'gh-Tr0ub4dor&3',
            'github.com',
            ['work'],
          ),
          ('Chase checking', SecretType.password, 'x', 'chase.com', ['bank']),
          (
            'AWS root',
            SecretType.totp,
            'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ',
            null,
            ['work'],
          ),
          (
            'Ledger',
            SecretType.seedPhrase,
            'abandon ability',
            null,
            <String>[],
          ),
          ('Recovery codes', SecretType.note, 'a1b2', null, <String>[]),
        ]) {
          await c.add(
            label: l,
            type: ty,
            secret: bytes(s),
            url: url,
            tags: tags,
            phoneOnly: ty == SecretType.seedPhrase,
          );
        }
      });
      addTearDown(() => t.runAsync(rig.stop));
      await t.pumpWidget(
        RpmDesktopApp(
          controller: c,
          themeMode: dark ? ThemeMode.dark : ThemeMode.light,
        ),
      );
      await settle(t);
      debugDisableShadows = false;
      addTearDown(() => debugDisableShadows = true);
      Future<void> shot(String name) async {
        await t.pump();
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/$name$suffix.png'),
        );
      }

      await t.tap(find.byKey(const Key('entry-GitHub')));
      await t.pump();
      await t.tap(find.byKey(const Key('reveal')));
      for (
        var i = 0;
        i < 400 && find.byKey(const Key('waiting-code')).evaluate().isEmpty;
        i++
      ) {
        await settle(t, 1);
      }
      await shot('waiting');
      for (
        var i = 0;
        i < 400 && find.byKey(const Key('revealed')).evaluate().isEmpty;
        i++
      ) {
        await settle(t, 1);
      }
      await shot('entry');
      await t.tap(find.byKey(const Key('hide')));
      await t.tap(find.byKey(const Key('entry-Ledger')));
      await t.pump();
      await shot('phone-only');
      await t.tap(find.byKey(const Key('new')));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('add-generate')));
      await t.pumpAndSettle();
      await shot('add');
      await t.tap(find.text('Cancel'));
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('open-settings')));
      await t.pump();
      await shot('settings');
      await t.pumpWidget(const SizedBox());
      await settle(t, 2);
    });
  }

  testWidgets('pair screen', (t) async {
    if (!autoUpdateGoldenFiles) {
      markTestSkipped('run with --update-goldens to render screens');
      return;
    }
    t.view.physicalSize = const Size(1180, 760) * 2;
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    late Rig rig;
    await t.runAsync(() async => rig = await Rig.start());
    addTearDown(() => t.runAsync(rig.stop));
    await t.pumpWidget(
      RpmDesktopApp(controller: rig.controller(), themeMode: ThemeMode.light),
    );
    await settle(t);
    await t.enterText(find.byKey(const Key('computer-name')), 'work-laptop');
    await t.tap(find.byKey(const Key('pair-start')));
    for (
      var i = 0;
      i < 200 && find.byKey(const Key('pair-qr')).evaluate().isEmpty;
      i++
    ) {
      await settle(t, 1);
    }
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/pair.png'),
    );
    await t.pumpWidget(const SizedBox());
    await settle(t, 2);
  });
}
