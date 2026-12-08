import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rpm_desktop/generator.dart';
import 'package:rpm_desktop/secret_clipboard.dart';

void main() {
  group('generatePassword', () {
    test('length, classes, no look-alikes', () {
      for (var i = 0; i < 500; i++) {
        final p = generatePassword(length: 12);
        expect(p.length, 12);
        expect(p, matches(RegExp('[a-z]')));
        expect(p, matches(RegExp('[A-Z]')));
        expect(p, matches(RegExp('[0-9]')));
        expect(p, matches(RegExp(r'[^A-Za-z0-9]')));
        expect(p, isNot(matches(RegExp('[Il1O0]'))));
      }
    });

    test('classes can be turned off; tiny lengths still hold every class', () {
      final p = generatePassword(length: 40, upper: false, symbols: false);
      expect(p, matches(RegExp(r'^[a-z0-9]{40}$')));
      expect(generatePassword(length: 1).length, 4);
    });

    test('not repeating', () {
      final seen = {for (var i = 0; i < 1000; i++) generatePassword()};
      expect(seen.length, 1000);
      expect(
        generatePassword(random: Random(1)),
        generatePassword(random: Random(1)),
      );
    });

    test('bits', () {
      expect(passwordBits().round(), 123);
      expect(
        passwordBits(
          upper: false,
          digits: false,
          symbols: false,
          length: 10,
        ).round(),
        46,
      );
    });
  });

  group('SecretClipboard', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    String? board;
    setUp(() {
      board = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              board = (call.arguments as Map)['text'] as String?;
            } else if (call.method == 'Clipboard.getData') {
              return {'text': board};
            }
            return null;
          });
    });

    test('clears after the delay', () async {
      final c = SecretClipboard(clearAfter: const Duration(milliseconds: 50));
      await c.copy('s3cret');
      expect(board, 's3cret');
      expect(c.secondsLeft, 1);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(board, '');
      expect(c.secondsLeft, isNull);
    });

    test('leaves something the user copied since alone', () async {
      final c = SecretClipboard(clearAfter: const Duration(milliseconds: 50));
      await c.copy('s3cret');
      board = 'my own text';
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(board, 'my own text');
    });

    test('clear on close', () async {
      final c = SecretClipboard();
      await c.copy('s3cret');
      await c.clear();
      expect(board, '');
      c.dispose();
    });
  });
}
