import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'noise.dart';

class FramingException implements Exception {
  final String message;
  FramingException(this.message);
  @override
  String toString() => 'FramingException: $message';
}

/// u16 big-endian length-prefixed frames over an arbitrary byte stream.
/// One frame = one Noise message (handshake or transport), so 65535 max.
///
/// Transport-agnostic: takes any `Stream<List<int>>` plus a write function,
/// so rpm_core stays free of dart:io.
class FramedConnection {
  final void Function(List<int>) _write;
  final Future<void> Function() _close;
  final _buf = BytesBuilder(copy: false);
  final _frames = Queue<Uint8List>();
  final _waiters = Queue<Completer<Uint8List>>();
  late final StreamSubscription<List<int>> _sub;
  Object? _error;
  bool _closed = false;

  FramedConnection(
    Stream<List<int>> input,
    this._write, {
    Future<void> Function()? close,
  }) : _close = close ?? (() async {}) {
    _sub = input.listen(
      _onData,
      onError: (Object e) => _fail(e),
      onDone: () => _fail(FramingException('connection closed')),
      cancelOnError: true,
    );
  }

  bool get isClosed => _closed;

  void _onData(List<int> data) {
    _buf.add(data);
    var bytes = _buf.takeBytes();
    var p = 0;
    while (bytes.length - p >= 2) {
      final len = (bytes[p] << 8) | bytes[p + 1];
      if (len == 0) {
        _fail(FramingException('empty frame'));
        return;
      }
      if (bytes.length - p - 2 < len) break;
      final f = Uint8List.fromList(bytes.sublist(p + 2, p + 2 + len));
      p += 2 + len;
      if (_waiters.isNotEmpty) {
        _waiters.removeFirst().complete(f);
      } else {
        _frames.add(f);
      }
    }
    if (p < bytes.length) _buf.add(bytes.sublist(p));
  }

  void _fail(Object e) {
    _error ??= e;
    while (_waiters.isNotEmpty) {
      _waiters.removeFirst().completeError(_error!);
    }
  }

  /// Next frame. Throws [FramingException] on close, or [TimeoutException].
  Future<Uint8List> readFrame({Duration? timeout}) {
    if (_frames.isNotEmpty) return Future.value(_frames.removeFirst());
    if (_error != null) return Future.error(_error!);
    final c = Completer<Uint8List>();
    _waiters.add(c);
    if (timeout == null) return c.future;
    return c.future.timeout(
      timeout,
      onTimeout: () {
        _waiters.remove(c);
        throw TimeoutException('frame read timed out', timeout);
      },
    );
  }

  void writeFrame(List<int> frame) {
    if (_closed) throw FramingException('closed');
    if (frame.isEmpty || frame.length > noiseMaxMessage) {
      throw FramingException('bad frame size ${frame.length}');
    }
    _write([frame.length >> 8, frame.length & 0xff, ...frame]);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _fail(FramingException('closed'));
    await _sub.cancel();
    await _close();
  }
}

/// Default ceiling for one application message (whole JSON+body). Blobs and
/// plaintexts are held in memory in v1, so this bounds memory per request.
const defaultMaxAppMessage = 256 * 1024 * 1024;
const _chunkData = noiseMaxMessage - 16 - 1; // tag + flag byte

/// Noise transport over a [FramedConnection]. Application messages of any
/// size are split into Noise messages: `flag u8 (1=more, 0=final) | data`.
class SecureChannel {
  final FramedConnection conn;
  final NoiseSession session;
  final int maxMessage;
  Future<void> _sendLock = Future.value();

  SecureChannel(
    this.conn,
    this.session, {
    this.maxMessage = defaultMaxAppMessage,
  });

  Uint8List get remoteStatic => session.remoteStatic;
  Uint8List get handshakeHash => session.handshakeHash;

  /// Sends one application message. Calls are serialized so nonces and
  /// frame order always agree.
  Future<void> send(Uint8List msg) {
    final f = _sendLock.then((_) => _send(msg));
    _sendLock = f.catchError((_) {});
    return f;
  }

  Future<void> _send(Uint8List msg) async {
    if (msg.length > maxMessage) throw FramingException('message too large');
    var p = 0;
    do {
      final end = (p + _chunkData) < msg.length ? p + _chunkData : msg.length;
      final last = end == msg.length;
      final pt = Uint8List(1 + end - p)
        ..[0] = last ? 0 : 1
        ..setRange(1, 1 + end - p, msg, p);
      conn.writeFrame(await session.encrypt(pt));
      pt.fillRange(0, pt.length, 0);
      p = end;
    } while (p < msg.length);
  }

  /// Receives one application message. Any decryption failure is fatal for
  /// the channel (caller must close it).
  Future<Uint8List> receive({Duration? timeout}) async {
    final out = BytesBuilder(copy: false);
    while (true) {
      final ct = await conn.readFrame(timeout: timeout);
      final pt = await session.decrypt(ct);
      if (pt.isEmpty || pt[0] > 1) throw FramingException('bad chunk flag');
      if (out.length + pt.length - 1 > maxMessage) {
        throw FramingException('message too large');
      }
      out.add(Uint8List.sublistView(pt, 1));
      if (pt[0] == 0) return out.toBytes();
    }
  }

  Future<void> close() => conn.close();
}

/// First byte of the first frame on a connection, outside Noise. Bound by the
/// Noise protocol name anyway: a wrong mode fails the handshake.
enum ConnectMode {
  session(1), // Noise_IK, host already trusted
  pair(2), // Noise_IKpsk2, psk from QR
  pubRequest(3), // manual pairing: "send me your static key", offer open only
  pairCode(4); // Noise_IKpsk2, psk derived from the typed pairing code

  final int wire;
  const ConnectMode(this.wire);
  static ConnectMode? fromWire(int b) {
    for (final m in values) {
      if (m.wire == b) return m;
    }
    return null;
  }
}

/// The keeper never answered the first handshake message: it never saw the
/// session, so trying again with a new one is safe.
class HandshakeTimeout extends TimeoutException {
  HandshakeTimeout(Duration d) : super('the phone did not answer', d);
}

/// Host side: runs the IK / IKpsk2 handshake as initiator.
Future<SecureChannel> clientHandshake(
  FramedConnection conn, {
  required NoiseKeyPair hostKey,
  required Uint8List keeperPub,
  Uint8List? psk,
  bool pskFromCode = false,
  Duration timeout = const Duration(seconds: 15),
  Uint8List? early,
}) async {
  final mode = psk == null
      ? ConnectMode.session
      : pskFromCode
      ? ConnectMode.pairCode
      : ConnectMode.pair;
  try {
    // payload1 can be replayed by whoever recorded it (IK), so only a
    // request that is safe to see twice goes there ([early]; see
    // RpmClient), with a timestamp the keeper checks against a replay cache.
    final (ini, m1) = await NoiseInitiator.start(
      staticKey: hostKey,
      remoteStatic: keeperPub,
      psk: psk,
      payload: early,
    );
    conn.writeFrame([mode.wire, ...m1]);
    final Uint8List m2;
    try {
      m2 = await conn.readFrame(timeout: timeout);
    } on TimeoutException {
      throw HandshakeTimeout(timeout);
    }
    final (sess, _) = await ini.finish(m2);
    return SecureChannel(conn, sess);
  } catch (_) {
    await conn.close();
    rethrow;
  }
}
