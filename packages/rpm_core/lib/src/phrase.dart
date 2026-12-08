import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'bip39_words.dart';
import 'hpke.dart';

/// The recovery phrase: 24 words that stand for 256 random bits, written in
/// the BIP39 word encoding (2048 English words, 8-bit SHA-256 checksum) so it
/// is familiar and typo-checked. Only the encoding is BIP39; the key is
/// derived differently from any crypto wallet, so the same words are not a
/// wallet and a wallet phrase is not an RPM phrase.
///
/// The phone shows the phrase once at setup, keeps only the public key, and
/// asks for the words again only to restore onto a new phone. The computer
/// never handles it (ARCHITECTURE.md section 8).
class RecoveryPhrase {
  /// 32 bytes of entropy.
  final Uint8List entropy;
  RecoveryPhrase._(this.entropy);

  static const wordCount = 24;

  static RecoveryPhrase generate() => RecoveryPhrase._(
    Uint8List.fromList(SecretKeyData.random(length: 32).bytes),
  );

  static Future<RecoveryPhrase> fromEntropy(List<int> e) async {
    if (e.length != 32) throw ArgumentError('entropy must be 32 bytes');
    return RecoveryPhrase._(Uint8List.fromList(e));
  }

  /// The 24 words.
  Future<List<String>> words() async {
    final cs = (await Sha256().hash(entropy)).bytes[0];
    // 256 bits + 8 checksum bits = 264 = 24 x 11.
    final bits = <int>[
      for (final b in [...entropy, cs])
        for (var i = 7; i >= 0; i--) (b >> i) & 1,
    ];
    return [
      for (var w = 0; w < wordCount; w++)
        bip39English[bits
            .sublist(w * 11, w * 11 + 11)
            .fold<int>(0, (a, bit) => (a << 1) | bit)],
    ];
  }

  /// Parses typed words: any case, any whitespace. Throws [PhraseException]
  /// naming the problem (unknown word and its position, count, checksum).
  static Future<RecoveryPhrase> parse(String text) async {
    final words = text
        .toLowerCase()
        .split(RegExp(r'[\s,]+'))
        .where((w) => w.isNotEmpty)
        .toList();
    if (words.length != wordCount) {
      throw PhraseException('expected $wordCount words, got ${words.length}');
    }
    final bits = <int>[];
    for (var i = 0; i < words.length; i++) {
      final idx = _index[words[i]];
      if (idx == null) {
        throw PhraseException(
          'word ${i + 1} ("${words[i]}") is not on the list',
        );
      }
      for (var b = 10; b >= 0; b--) {
        bits.add((idx >> b) & 1);
      }
    }
    final bytes = Uint8List(33);
    for (var i = 0; i < 33; i++) {
      bytes[i] = bits
          .sublist(i * 8, i * 8 + 8)
          .fold<int>(0, (a, bit) => (a << 1) | bit);
    }
    final entropy = Uint8List.sublistView(bytes, 0, 32);
    if ((await Sha256().hash(entropy)).bytes[0] != bytes[32]) {
      throw PhraseException('checksum does not match (a word is wrong)');
    }
    return RecoveryPhrase._(Uint8List.fromList(entropy));
  }

  /// The recovery key pair (X25519, RFC 9180 DeriveKeyPair). The phone keeps
  /// only [HpkeKeyPair.pk].
  Future<HpkeKeyPair> keyPair() => HpkeKeyPair.derive([
    ...utf8.encode('RPM recovery phrase v1'),
    ...entropy,
  ]);

  /// True if [word] is on the list (for input hints).
  static bool isWord(String word) => _index.containsKey(word.toLowerCase());

  /// List words starting with [prefix] (for autocomplete).
  static Iterable<String> complete(String prefix) {
    final p = prefix.toLowerCase();
    return p.isEmpty ? const [] : bip39English.where((w) => w.startsWith(p));
  }

  void wipe() => entropy.fillRange(0, entropy.length, 0);
}

final _index = {
  for (var i = 0; i < bip39English.length; i++) bip39English[i]: i,
};

class PhraseException implements Exception {
  final String message;
  PhraseException(this.message);
  @override
  String toString() => 'PhraseException: $message';
}
