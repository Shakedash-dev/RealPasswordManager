import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:rps_core/rps_core.dart';
import 'package:test/test.dart';

Uint8List _b(String s) => Uint8List.fromList(utf8.encode(s));
String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
Uint8List _unhex(String s) {
  final out = Uint8List(s.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(s.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

Uint8List _psk() => Uint8List.fromList(List.generate(32, (i) => i * 7 + 1));

/// Runs a full handshake. Returns (initiatorSession, responderSession).
Future<(NoiseSession, NoiseSession)> _handshake(
  NoiseKeyPair i,
  NoiseKeyPair r, {
  Uint8List? psk,
}) async {
  final (ini, m1) = await NoiseInitiator.start(
    staticKey: i,
    remoteStatic: r.pub,
    psk: psk,
    payload: _b('hello'),
  );
  final resp = await NoiseResponder.read(staticKey: r, msg1: m1, psk: psk);
  expect(resp.payload1, _b('hello'));
  expect(resp.remoteStatic, i.pub);
  final (m2, rs) = await resp.respond(payload: _b('world'));
  final (is_, p2) = await ini.finish(m2);
  expect(p2, _b('world'));
  return (is_, rs);
}

String? _findPython() {
  final candidates = [
    Platform.environment['RPS_NOISE_PY'],
    '/opt/nvenv/bin/python',
    'python3',
  ].whereType<String>();
  for (final c in candidates) {
    try {
      final r = Process.runSync(c, ['-c', 'import noise']);
      if (r.exitCode == 0) return c;
    } catch (_) {}
  }
  return null;
}

class _Peer {
  final Process p;
  final Stream<String> _lines;
  late final StreamIterator<String> _it = StreamIterator(_lines);
  _Peer(this.p)
    : _lines = p.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .asBroadcastStream();

  static Future<_Peer> start(String py, List<String> args) async {
    final p = await Process.start(py, [
      '-I',
      'test/interop/noise_peer.py',
      ...args,
    ]);
    p.stderr.transform(utf8.decoder).listen(stderr.write);
    return _Peer(p);
  }

  Future<Uint8List> read() async {
    if (!await _it.moveNext()) throw StateError('peer closed');
    return _unhex(_it.current.trim());
  }

  void write(List<int> b) => p.stdin.writeln(_hex(b));

  Future<void> done() async {
    await p.stdin.close();
    expect(await p.exitCode, 0);
  }
}

void main() {
  late NoiseKeyPair host, keeper;
  setUp(() async {
    host = await NoiseKeyPair.generate();
    keeper = await NoiseKeyPair.generate();
  });

  group('dart <-> dart', () {
    for (final usePsk in [false, true]) {
      test('roundtrip psk=$usePsk', () async {
        final (a, b) = await _handshake(
          host,
          keeper,
          psk: usePsk ? _psk() : null,
        );
        expect(a.handshakeHash, b.handshakeHash);
        expect(a.remoteStatic, keeper.pub);
        expect(b.remoteStatic, host.pub);
        for (var i = 0; i < 5; i++) {
          expect(await b.decrypt(await a.encrypt(_b('a$i'))), _b('a$i'));
          expect(await a.decrypt(await b.encrypt(_b('b$i'))), _b('b$i'));
        }
      });
    }

    test('psk and non-psk handshakes do not interoperate', () async {
      final (_, m1) = await NoiseInitiator.start(
        staticKey: host,
        remoteStatic: keeper.pub,
        psk: _psk(),
      );
      // Responder without psk must reject (different protocol name -> h).
      expect(
        NoiseResponder.read(staticKey: keeper, msg1: m1),
        throwsA(isA<NoiseException>()),
      );
    });

    test('fromPrivate reproduces public key', () async {
      final k2 = await NoiseKeyPair.fromPrivate(host.priv);
      expect(k2.pub, host.pub);
    });

    test('tampered message 1 rejected (every byte)', () async {
      final (_, m1) = await NoiseInitiator.start(
        staticKey: host,
        remoteStatic: keeper.pub,
        payload: _b('x'),
      );
      // Flipping any byte of e, encrypted s or payload must fail.
      for (var i = 0; i < m1.length; i++) {
        final t = Uint8List.fromList(m1)..[i] ^= 0x01;
        await expectLater(
          NoiseResponder.read(staticKey: keeper, msg1: t),
          throwsA(isA<NoiseException>()),
          reason: 'byte $i',
        );
      }
    });

    test('tampered message 2 rejected', () async {
      final (ini, m1) = await NoiseInitiator.start(
        staticKey: host,
        remoteStatic: keeper.pub,
      );
      final r = await NoiseResponder.read(staticKey: keeper, msg1: m1);
      final (m2, _) = await r.respond(payload: _b('p'));
      for (var i = 0; i < m2.length; i++) {
        // finish() mutates state, so restart for each attempt.
        final (ini2, m1b) = await NoiseInitiator.start(
          staticKey: host,
          remoteStatic: keeper.pub,
        );
        final r2 = await NoiseResponder.read(staticKey: keeper, msg1: m1b);
        final (m2b, _) = await r2.respond(payload: _b('p'));
        final t = Uint8List.fromList(m2b)..[i] ^= 0x80;
        await expectLater(
          ini2.finish(t),
          throwsA(isA<NoiseException>()),
          reason: 'byte $i',
        );
      }
      // Sanity: untampered still works.
      await ini.finish(m2);
    });

    test('truncated messages rejected', () async {
      final (ini, m1) = await NoiseInitiator.start(
        staticKey: host,
        remoteStatic: keeper.pub,
      );
      await expectLater(
        NoiseResponder.read(
          staticKey: keeper,
          msg1: m1.sublist(0, m1.length - 1),
        ),
        throwsA(isA<NoiseException>()),
      );
      await expectLater(
        ini.finish(Uint8List(10)),
        throwsA(isA<NoiseException>()),
      );
    });

    test('wrong responder static key: responder cannot read msg1', () async {
      final other = await NoiseKeyPair.generate();
      final (_, m1) = await NoiseInitiator.start(
        staticKey: host,
        remoteStatic: keeper.pub,
      );
      await expectLater(
        NoiseResponder.read(staticKey: other, msg1: m1),
        throwsA(isA<NoiseException>()),
      );
    });

    test('initiator expecting wrong keeper static fails', () async {
      // Host believes keeper key is `other`, real keeper answers.
      final other = await NoiseKeyPair.generate();
      final (_, m1) = await NoiseInitiator.start(
        staticKey: host,
        remoteStatic: other.pub,
      );
      await expectLater(
        NoiseResponder.read(staticKey: keeper, msg1: m1),
        throwsA(isA<NoiseException>()),
      );
    });

    test('impostor keeper with its own key cannot complete', () async {
      // MITM answers msg1 meant for keeper: it cannot decrypt it.
      final mitm = await NoiseKeyPair.generate();
      final (_, m1) = await NoiseInitiator.start(
        staticKey: host,
        remoteStatic: keeper.pub,
      );
      await expectLater(
        NoiseResponder.read(staticKey: mitm, msg1: m1),
        throwsA(isA<NoiseException>()),
      );
    });

    test('wrong psk rejected by responder', () async {
      final bad = Uint8List(32)..fillRange(0, 32, 9);
      final (ini, m1) = await NoiseInitiator.start(
        staticKey: host,
        remoteStatic: keeper.pub,
        psk: _psk(),
      );
      // psk2 only enters after msg1, so responder reads msg1 fine...
      final r = await NoiseResponder.read(
        staticKey: keeper,
        msg1: m1,
        psk: bad,
      );
      final (m2, _) = await r.respond();
      // ...but the initiator rejects msg2.
      await expectLater(ini.finish(m2), throwsA(isA<NoiseException>()));
    });

    test(
      'wrong psk: responder session cannot read initiator traffic',
      () async {
        // Even if an attacker ignored finish() failure, keys differ.
        final bad = Uint8List(32)..fillRange(0, 32, 9);
        final (_, m1) = await NoiseInitiator.start(
          staticKey: host,
          remoteStatic: keeper.pub,
          psk: bad,
        );
        final r = await NoiseResponder.read(
          staticKey: keeper,
          msg1: m1,
          psk: _psk(),
        );
        final (_, rs) = await r.respond();
        await expectLater(
          rs.decrypt(Uint8List(32)),
          throwsA(isA<NoiseException>()),
        );
      },
    );

    test('bad psk length is an ArgumentError', () async {
      expect(
        () => NoiseInitiator.start(
          staticKey: host,
          remoteStatic: keeper.pub,
          psk: Uint8List(31),
        ),
        throwsArgumentError,
      );
    });

    test(
      'replayed / reordered / tampered transport ciphertext rejected',
      () async {
        final (a, b) = await _handshake(host, keeper);
        final c0 = await a.encrypt(_b('one'));
        final c1 = await a.encrypt(_b('two'));
        expect(await b.decrypt(c0), _b('one'));
        // Replay of c0 at nonce 1 fails.
        await expectLater(b.decrypt(c0), throwsA(isA<NoiseException>()));
        // Failure must not advance the counter: c1 still decrypts.
        expect(await b.decrypt(c1), _b('two'));
        // Tamper.
        final c2 = await a.encrypt(_b('three'));
        final t = Uint8List.fromList(c2)..[0] ^= 1;
        await expectLater(b.decrypt(t), throwsA(isA<NoiseException>()));
        expect(await b.decrypt(c2), _b('three'));
        // Reflection: own ciphertext back to sender fails (directional keys).
        final c3 = await a.encrypt(_b('four'));
        await expectLater(a.decrypt(c3), throwsA(isA<NoiseException>()));
      },
    );

    test('replayed msg1 yields a session the attacker cannot use', () async {
      // IK msg1 is replayable to the responder (known Noise property). The
      // replayed responder session uses a fresh responder ephemeral, so
      // traffic from the original initiator session does not decrypt.
      final (ini, m1) = await NoiseInitiator.start(
        staticKey: host,
        remoteStatic: keeper.pub,
      );
      final r1 = await NoiseResponder.read(staticKey: keeper, msg1: m1);
      final (m2, _) = await r1.respond();
      final (iSess, _) = await ini.finish(m2);
      final r2 = await NoiseResponder.read(staticKey: keeper, msg1: m1);
      final (_, replaySess) = await r2.respond();
      final ct = await iSess.encrypt(_b('secret'));
      await expectLater(replaySess.decrypt(ct), throwsA(isA<NoiseException>()));
    });

    test('message size limits', () async {
      final (a, _) = await _handshake(host, keeper);
      await a.encrypt(Uint8List(noiseMaxMessage - 16));
      await expectLater(
        a.encrypt(Uint8List(noiseMaxMessage - 15)),
        throwsA(isA<NoiseException>()),
      );
    });
  });

  group('interop with python noiseprotocol', () {
    final py = _findPython();
    final skip = py == null ? 'python noiseprotocol not available' : null;

    for (final usePsk in [false, true]) {
      test('dart initiator -> python responder psk=$usePsk', () async {
        final psk = usePsk ? _psk() : null;
        final peer = await _Peer.start(py!, [
          'responder',
          psk == null ? '-' : _hex(psk),
          _hex(keeper.priv),
          '-',
        ]);
        final (ini, m1) = await NoiseInitiator.start(
          staticKey: host,
          remoteStatic: keeper.pub,
          psk: psk,
          payload: _b('init-payload'),
        );
        peer.write(m1);
        final m2 = await peer.read();
        final pyHash = await peer.read();
        final (sess, p2) = await ini.finish(m2);
        expect(p2, _b('resp-payload'));
        expect(_hex(sess.handshakeHash), _hex(pyHash));
        for (var i = 0; i < 3; i++) {
          peer.write(await sess.encrypt(_b('abcdef$i')));
          expect(await sess.decrypt(await peer.read()), _b('${i}fedcba'));
        }
        expect(await peer.read(), _b('init-payload'));
        await peer.done();
      }, skip: skip);

      test('python initiator -> dart responder psk=$usePsk', () async {
        final psk = usePsk ? _psk() : null;
        final peer = await _Peer.start(py!, [
          'initiator',
          psk == null ? '-' : _hex(psk),
          _hex(host.priv),
          _hex(keeper.pub),
        ]);
        final m1 = await peer.read();
        final r = await NoiseResponder.read(
          staticKey: keeper,
          msg1: m1,
          psk: psk,
        );
        expect(r.payload1, _b('init-payload'));
        expect(r.remoteStatic, host.pub);
        final (m2, sess) = await r.respond(payload: _b('resp-payload'));
        peer.write(m2);
        final pyHash = await peer.read();
        expect(_hex(sess.handshakeHash), _hex(pyHash));
        for (var i = 0; i < 3; i++) {
          expect(
            await sess.decrypt(await peer.read()),
            _b('ping-from-python-$i'),
          );
          peer.write(await sess.encrypt(_b('pong-from-dart-$i')));
          expect(await peer.read(), _b('pong-from-dart-$i'));
        }
        expect(await peer.read(), _b('resp-payload'));
        await peer.done();
      }, skip: skip);
    }

    test('python rejects dart msg1 with wrong psk', () async {
      final peer = await _Peer.start(py!, [
        'responder',
        _hex(_psk()),
        _hex(keeper.priv),
        '-',
      ]);
      // psk2: python reads msg1 fine, then our finish() must reject msg2.
      final (ini, m1) = await NoiseInitiator.start(
        staticKey: host,
        remoteStatic: keeper.pub,
        psk: Uint8List(32)..fillRange(0, 32, 3),
        payload: _b('init-payload'),
      );
      peer.write(m1);
      final m2 = await peer.read();
      await expectLater(ini.finish(m2), throwsA(isA<NoiseException>()));
      peer.p.kill();
      await peer.p.exitCode;
    }, skip: skip);
  });
}
