import 'dart:math';
import 'dart:typed_data';

import 'package:rps_core/rps_core.dart';
import 'package:test/test.dart';

Uint8List rnd(int n, [int seed = 1]) {
  final r = Random(seed);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

void main() {
  final id = rnd(16, 2);
  final dek = rnd(32, 3);
  final wrap = rnd(60, 4);

  Future<Uint8List> seal(Uint8List pt, {int chunk = 1024, Uint8List? rec}) =>
      sealBlob(
        entryId: id,
        type: SecretType.file,
        wrappedDek: wrap,
        dek: dek,
        plaintext: pt,
        chunkSize: chunk,
        recoveryWrap: rec,
      );

  group('roundtrip', () {
    for (final n in [0, 1, 1023, 1024, 1025, 5000, 70000]) {
      test('size $n', () async {
        final pt = rnd(n, n + 7);
        final blob = await seal(pt);
        expect(await openBlob(blob, dek), pt);
      });
    }
    test('header fields and recovery wrap', () async {
      final blob = await seal(rnd(10), rec: rnd(80, 9));
      final (h, _) = parseBlobHeader(blob);
      expect(h.entryId, id);
      expect(h.type, SecretType.file);
      expect(h.wrappedDek, wrap);
      expect(h.recoveryWrap, rnd(80, 9));
    });
    test('same plaintext gives different blobs', () async {
      final a = await seal(rnd(50));
      final b = await seal(rnd(50));
      expect(a, isNot(b));
    });
  });

  group('tamper', () {
    test('wrong key', () async {
      final blob = await seal(rnd(3000));
      expect(openBlob(blob, rnd(32, 99)), throwsA(isA<BlobFormatException>()));
    });
    test('every single-byte flip is rejected', () async {
      final blob = await seal(rnd(2500));
      for (var i = 0; i < blob.length; i++) {
        final bad = Uint8List.fromList(blob)..[i] ^= 0x01;
        await expectLater(
          openBlob(bad, dek),
          throwsA(anything),
          reason: 'flip at byte $i accepted',
        );
      }
    });
    test('truncating at chunk boundary is rejected', () async {
      final blob = await seal(rnd(3000)); // 3 chunks of 1024
      final (_, start) = parseBlobHeader(blob);
      final firstChunkEnd = start + 4 + 1024 + 16;
      final cut = blob.sublist(0, firstChunkEnd);
      expect(openBlob(cut, dek), throwsA(isA<BlobFormatException>()));
    });
    test('dropping last chunk of multi-chunk is rejected', () async {
      final blob = await seal(rnd(3000));
      final cut = blob.sublist(0, blob.length - (4 + (3000 - 2048) + 16));
      expect(openBlob(cut, dek), throwsA(isA<BlobFormatException>()));
    });
    test('reordering chunks is rejected', () async {
      final blob = await seal(rnd(2048)); // exactly 2 full chunks
      final (_, s) = parseBlobHeader(blob);
      final c = 4 + 1024 + 16;
      final swapped = Uint8List.fromList([
        ...blob.sublist(0, s),
        ...blob.sublist(s + c, s + 2 * c),
        ...blob.sublist(s, s + c),
      ]);
      expect(openBlob(swapped, dek), throwsA(isA<BlobFormatException>()));
    });
    test('trailing garbage is rejected', () async {
      final blob = await seal(rnd(100));
      final bad = Uint8List.fromList([...blob, 0, 0, 0, 0]);
      expect(openBlob(bad, dek), throwsA(anything));
    });
    test('header from another entry spliced in is rejected', () async {
      final a = await seal(rnd(100));
      final other = await sealBlob(
        entryId: rnd(16, 55),
        type: SecretType.file,
        wrappedDek: wrap,
        dek: dek,
        plaintext: rnd(100),
        chunkSize: 1024,
      );
      final (_, sa) = parseBlobHeader(a);
      final (_, so) = parseBlobHeader(other);
      final franken = Uint8List.fromList([
        ...other.sublist(0, so),
        ...a.sublist(sa),
      ]);
      expect(openBlob(franken, dek), throwsA(anything));
    });
  });

  group('parser hardening', () {
    test('garbage and short inputs', () {
      for (final b in [Uint8List(0), Uint8List(3), rnd(200, 5)]) {
        expect(() => parseBlobHeader(b), throwsA(isA<BlobFormatException>()));
      }
    });
    test('absurd chunk size is rejected without allocating', () async {
      final blob = await seal(rnd(10));
      final bad = Uint8List.fromList(blob);
      ByteData.sublistView(bad).setUint32(22, 0x7fffffff);
      expect(() => parseBlobHeader(bad), throwsA(isA<BlobFormatException>()));
    });
    test('bad args', () {
      expect(
        () => sealBlob(
          entryId: Uint8List(15),
          type: SecretType.note,
          wrappedDek: wrap,
          dek: dek,
          plaintext: Uint8List(1),
        ),
        throwsArgumentError,
      );
    });
  });
}
