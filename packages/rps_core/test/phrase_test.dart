import 'dart:typed_data';

import 'package:rps_core/rps_core.dart';
import 'package:test/test.dart';

void main() {
  // Official BIP39 vectors (trezor/python-mnemonic vectors.json), 256-bit.
  final vectors = {
    '00' * 32: '${'abandon ' * 23}art',
    '7f' * 32:
        'legal winner thank year wave sausage worth useful legal winner thank '
        'year wave sausage worth useful legal winner thank year wave sausage '
        'worth title',
    '80' * 32:
        'letter advice cage absurd amount doctor acoustic avoid letter advice '
        'cage absurd amount doctor acoustic avoid letter advice cage absurd '
        'amount doctor acoustic bless',
    'ff' * 32: '${'zoo ' * 23}vote',
  };

  test('BIP39 word encoding matches the official vectors', () async {
    for (final e in vectors.entries) {
      final p = await RecoveryPhrase.fromEntropy(hexDecode(e.key));
      expect((await p.words()).join(' '), e.value);
      final back = await RecoveryPhrase.parse(e.value);
      expect(hexEncode(back.entropy), e.key);
    }
  });

  test('round trip, case and spacing ignored, same key both ways', () async {
    final p = RecoveryPhrase.generate();
    final words = await p.words();
    expect(words, hasLength(24));
    final typed = '  ${words.map((w) => w.toUpperCase()).join('\n ')} ';
    final q = await RecoveryPhrase.parse(typed);
    expect(q.entropy, p.entropy);
    expect((await q.keyPair()).pk, (await p.keyPair()).pk);
    expect((await p.keyPair()).pk, hasLength(32));
  });

  test('typos are caught and named', () async {
    final words = await RecoveryPhrase.generate().words();
    Future<void> bad(List<String> w, String msg) => expectLater(
      RecoveryPhrase.parse(w.join(' ')),
      throwsA(
        isA<PhraseException>().having((e) => e.message, 'm', contains(msg)),
      ),
    );
    await bad(words.sublist(0, 23), 'expected 24 words, got 23');
    await bad([
      ...words.sublist(0, 4),
      'notaword',
      ...words.sublist(5),
    ], 'word 5 ("notaword")');
    // All words valid, checksum wrong: 'abandon' x24 (the real last word
    // for zero entropy is 'art').
    await bad(List.filled(24, 'abandon'), 'checksum');
  });

  test('key derivation is fixed (regression vector)', () async {
    final p = await RecoveryPhrase.fromEntropy(Uint8List(32));
    final pk = hexEncode((await p.keyPair()).pk);
    // A change here would orphan every user's phrase.
    expect(
      pk,
      '664d21755c985840e7d6be880c9a17e3b963ec43e0a6b3d71f30c986e94a681d',
    );
  });

  test('autocomplete helpers', () {
    expect(RecoveryPhrase.isWord('Abandon'), isTrue);
    expect(RecoveryPhrase.isWord('abando'), isFalse);
    expect(RecoveryPhrase.complete('zo').toList(), ['zone', 'zoo']);
  });
}
