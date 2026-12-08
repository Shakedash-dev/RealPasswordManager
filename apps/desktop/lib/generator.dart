import 'dart:math';

/// Random passwords from a cryptographic RNG. Every enabled class appears
/// at least once; look-alike characters (Il1O0) are left out.
String generatePassword({
  int length = 20,
  bool upper = true,
  bool digits = true,
  bool symbols = true,
  Random? random,
}) {
  final r = random ?? Random.secure();
  const lowerSet = 'abcdefghijkmnopqrstuvwxyz';
  const upperSet = 'ABCDEFGHJKLMNPQRSTUVWXYZ';
  const digitSet = '23456789';
  const symbolSet = '!@#\$%^&*-_=+?';
  final sets = [
    lowerSet,
    if (upper) upperSet,
    if (digits) digitSet,
    if (symbols) symbolSet,
  ];
  length = max(length, sets.length);
  final all = sets.join();
  final out = [
    for (final s in sets) s[r.nextInt(s.length)],
    for (var i = sets.length; i < length; i++) all[r.nextInt(all.length)],
  ]..shuffle(r);
  return out.join();
}

/// Strength in bits for a generated password of this shape.
double passwordBits({
  int length = 20,
  bool upper = true,
  bool digits = true,
  bool symbols = true,
}) {
  final n = 25 + (upper ? 24 : 0) + (digits ? 8 : 0) + (symbols ? 13 : 0);
  return length * log(n) / ln2;
}
