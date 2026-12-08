import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:rpm_core/rpm_core.dart';
import 'package:test/test.dart';

void main() {
  group('FramedConnection', () {
    test('reassembles frames split at every boundary', () async {
      final frames = [
        Uint8List.fromList([1, 2, 3]),
        Uint8List.fromList(List.generate(300, (i) => i & 0xff)),
        Uint8List.fromList([9]),
      ];
      final wire = <int>[];
      for (final f in frames) {
        wire.addAll([f.length >> 8, f.length & 0xff, ...f]);
      }
      for (var split = 1; split < wire.length; split += 7) {
        final c = StreamController<List<int>>();
        final conn = FramedConnection(c.stream, (_) {});
        for (var i = 0; i < wire.length; i += split) {
          c.add(wire.sublist(i, (i + split).clamp(0, wire.length)));
        }
        for (final f in frames) {
          expect(await conn.readFrame(), f);
        }
        await conn.close();
      }
    });

    test('empty frame and close are errors', () async {
      final c = StreamController<List<int>>();
      final conn = FramedConnection(c.stream, (_) {});
      c.add([0, 0]);
      await expectLater(conn.readFrame(), throwsA(isA<FramingException>()));
      final c2 = StreamController<List<int>>();
      final conn2 = FramedConnection(c2.stream, (_) {});
      final f = conn2.readFrame();
      await c2.close();
      await expectLater(f, throwsA(isA<FramingException>()));
    });

    test('read timeout', () async {
      final c = StreamController<List<int>>();
      final conn = FramedConnection(c.stream, (_) {});
      await expectLater(
        conn.readFrame(timeout: Duration(milliseconds: 20)),
        throwsA(isA<TimeoutException>()),
      );
    });

    test('write rejects oversize frames', () {
      final conn = FramedConnection(const Stream.empty(), (_) {});
      expect(
        () => conn.writeFrame(Uint8List(65536)),
        throwsA(isA<FramingException>()),
      );
      expect(() => conn.writeFrame([]), throwsA(isA<FramingException>()));
    });
  });

  group('SecureChannel', () {
    Future<(SecureChannel, SecureChannel)> pair({
      int max = defaultMaxAppMessage,
    }) async {
      final a2b = StreamController<List<int>>();
      final b2a = StreamController<List<int>>();
      final ca = FramedConnection(b2a.stream, a2b.add);
      final cb = FramedConnection(a2b.stream, b2a.add);
      final hk = await NoiseKeyPair.generate();
      final kk = await NoiseKeyPair.generate();
      final clientF = clientHandshake(ca, hostKey: hk, keeperPub: kk.pub);
      final first = await cb.readFrame();
      expect(first[0], ConnectMode.session.wire);
      final r = await NoiseResponder.read(
        staticKey: kk,
        msg1: Uint8List.sublistView(first, 1),
      );
      final (m2, sess) = await r.respond();
      cb.writeFrame(m2);
      final client = await clientF;
      return (client, SecureChannel(cb, sess, maxMessage: max));
    }

    test('small, empty and multi-chunk messages', () async {
      final (a, b) = await pair();
      for (final n in [0, 1, 65518, 65519, 200000, 3 * 1024 * 1024 + 5]) {
        final m = Uint8List.fromList(List.generate(n, (i) => (i * 31) & 0xff));
        final f = b.receive();
        await a.send(m);
        expect(await f, m, reason: 'size $n');
      }
    });

    test('concurrent sends stay ordered', () async {
      final (a, b) = await pair();
      final msgs = [
        for (var i = 0; i < 20; i++) utf8.encode('m$i' * (i * 5000 + 1)),
      ];
      final sends = [for (final m in msgs) a.send(Uint8List.fromList(m))];
      for (final m in msgs) {
        expect(await b.receive(), m);
      }
      await Future.wait(sends);
    });

    test('receiver enforces max message size', () async {
      final (a, b) = await pair(max: 100000);
      final f = expectLater(b.receive(), throwsA(isA<FramingException>()));
      await a.send(Uint8List(200000));
      await f;
    });
  });

  group('protocol', () {
    test('message encode/decode', () {
      final m = RpmMessage({'op': 'x', 'n': 1}, Uint8List.fromList([1, 2, 3]));
      final d = RpmMessage.decode(m.encode());
      expect(d.json, {'op': 'x', 'n': 1});
      expect(d.body, [1, 2, 3]);
    });

    test('rejects malformed', () {
      expect(
        () => RpmMessage.decode(Uint8List(3)),
        throwsA(isA<ProtocolException>()),
      );
      expect(
        () => RpmMessage.decode(Uint8List.fromList([0, 0, 0, 9, 1])),
        throwsA(isA<ProtocolException>()),
      );
      final notObj = utf8.encode('[1]');
      expect(
        () => RpmMessage.decode(
          Uint8List.fromList([0, 0, 0, notObj.length, ...notObj]),
        ),
        throwsA(isA<ProtocolException>()),
      );
      final bad = utf8.encode('{x');
      expect(
        () => RpmMessage.decode(
          Uint8List.fromList([0, 0, 0, bad.length, ...bad]),
        ),
        throwsA(isA<ProtocolException>()),
      );
    });

    test('error responses surface as RpmError', () {
      expect(
        () => checkResponse(errorResponse(1, ErrorCode.denied, 'no')),
        throwsA(isA<RpmError>().having((e) => e.code, 'code', 'denied')),
      );
    });

    test('entry id parsing', () {
      expect(entryIdFromWire('00' * 16).length, 16);
      for (final bad in [null, 1, 'zz' * 16, '00' * 15]) {
        expect(() => entryIdFromWire(bad), throwsA(isA<RpmError>()));
      }
    });
  });
}
