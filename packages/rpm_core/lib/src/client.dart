import 'dart:typed_data';

import 'framing.dart';
import 'noise.dart';
import 'protocol.dart';

/// Where the host keeps its session token (clone detection, see
/// `TrustedHost.token`). [write] must be durable before it returns.
abstract interface class SessionTokens {
  String? read();
  Future<void> write(String token);
}

/// Largest first request sent early (one Noise message, with room).
const maxEarlyRequest = 32 * 1024;

/// Host-side request/response client over a [SecureChannel].
/// One request in flight at a time (the keeper handles them sequentially).
class RpmClient {
  SecureChannel? _channel;
  final SessionTokens? tokens;
  int _id = 0;
  bool _tokSent = false;
  Future<void> _lock = Future.value();

  // Deferred handshake (see [deferred]).
  FramedConnection? _conn;
  NoiseKeyPair? _hostKey;
  Uint8List? _keeperPub;
  Duration _hsTimeout = const Duration(seconds: 15);
  DateTime Function() _now = DateTime.now;
  void Function()? _onHandshake;

  RpmClient(SecureChannel channel, {this.tokens}) : _channel = channel;

  RpmClient._deferred(this.tokens);

  SecureChannel get channel => _channel!;

  /// Like [connect], but the handshake waits for the first request, which
  /// then travels inside the first handshake message when it is in
  /// [earlyOps]: one relay trip less. The handshake timeout
  /// ([HandshakeTimeout]) surfaces from that first request.
  static RpmClient deferred(
    FramedConnection conn, {
    required NoiseKeyPair hostKey,
    required Uint8List keeperPub,
    Duration timeout = const Duration(seconds: 15),
    SessionTokens? tokens,
    DateTime Function()? now,
    void Function()? onHandshake,
  }) => RpmClient._deferred(tokens)
    .._conn = conn
    .._hostKey = hostKey
    .._keeperPub = keeperPub
    .._hsTimeout = timeout
    .._now = now ?? DateTime.now
    .._onHandshake = onHandshake;

  /// Connects as an already-paired host (Noise_IK).
  static Future<RpmClient> connect(
    FramedConnection conn, {
    required NoiseKeyPair hostKey,
    required Uint8List keeperPub,
    Duration timeout = const Duration(seconds: 15),
    SessionTokens? tokens,
  }) async {
    return RpmClient(
      await clientHandshake(
        conn,
        hostKey: hostKey,
        keeperPub: keeperPub,
        timeout: timeout,
      ),
      tokens: tokens,
    );
  }

  /// Pairs (Noise_IKpsk2 + pair_hello). Returns the client and the keeper's
  /// reply (`name`, `version`). Throws [RpmError] if declined on the phone.
  static Future<(RpmClient, RpmMessage)> pair(
    FramedConnection conn, {
    required NoiseKeyPair hostKey,
    required Uint8List keeperPub,
    required Uint8List psk,
    required String hostName,
    bool pskFromCode = false,
    Map<String, dynamic>? helloExtra,
    Duration timeout = const Duration(minutes: 2),
    void Function(String code)? onMatchCode,
    SessionTokens? tokens,
  }) async {
    final c = RpmClient(
      await clientHandshake(
        conn,
        hostKey: hostKey,
        keeperPub: keeperPub,
        psk: psk,
        pskFromCode: pskFromCode,
      ),
      tokens: tokens,
    );
    // pair_hello carries no token; its answer holds the first one.
    c._tokSent = true;
    try {
      final r = await c.request(
        Op.pairHello,
        {'name': hostName, ...?helloExtra},
        timeout: timeout,
        onMatchCode: onMatchCode,
      );
      return (c, r);
    } catch (_) {
      await c.close();
      rethrow;
    }
  }

  /// Sends a request and waits for its response. Throws [RpmError] on an
  /// error response. [timeout] must cover the user reaching for the phone.
  Future<RpmMessage> request(
    String op,
    Map<String, dynamic> args, {
    Uint8List? body,
    Duration timeout = const Duration(minutes: 2),
    void Function(String code)? onMatchCode,
  }) {
    final f = _lock.then((_) async {
      var id = ++_id;
      // First request of the session carries the session token.
      final tok = !_tokSent ? tokens?.read() : null;
      _tokSent = true;
      Uint8List msg(int id, {int? ts}) => RpmMessage({
        ...args,
        'op': op,
        'id': id,
        'tok': ?tok,
        'ts': ?ts,
      }, body).encode();
      var early = false;
      if (_channel == null) {
        final m = msg(id, ts: _now().millisecondsSinceEpoch);
        early = earlyOps.contains(op) && m.length <= maxEarlyRequest;
        _channel = await clientHandshake(
          _conn!,
          hostKey: _hostKey!,
          keeperPub: _keeperPub!,
          timeout: _hsTimeout,
          early: early ? m : null,
        );
        _onHandshake?.call();
      }
      if (!early) await channel.send(msg(id));
      while (true) {
        final resp = RpmMessage.decode(await channel.receive(timeout: timeout));
        if (resp.json['id'] != id) {
          throw ProtocolException('response id mismatch');
        }
        // Interim: the code the phone made for this request. The user
        // types it on the phone; the answer follows.
        final code = resp.json['code'];
        if (!resp.json.containsKey('ok') && code is String) {
          onMatchCode?.call(code);
          continue;
        }
        final next = resp.json['next'];
        if (next is String) await tokens?.write(next);
        final err = resp.json['error'];
        if (early && err is Map && err['code'] == ErrorCode.earlyRefused) {
          // Too old, seen before, or not allowed early: send it again the
          // normal way, inside the channel.
          early = false;
          id = ++_id;
          await channel.send(msg(id));
          continue;
        }
        return checkResponse(resp);
      }
    });
    _lock = f.then((_) {}, onError: (_) {});
    return f;
  }

  Future<void> close() => _channel?.close() ?? _conn!.close();
}

/// [SessionTokens] in memory (tests, demos).
class MemoryTokens implements SessionTokens {
  String? value;
  MemoryTokens([this.value]);
  @override
  String? read() => value;
  @override
  Future<void> write(String token) async => value = token;
}
