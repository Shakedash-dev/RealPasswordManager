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

/// Host-side request/response client over an established [SecureChannel].
/// One request in flight at a time (the keeper handles them sequentially).
class RpmClient {
  final SecureChannel channel;
  final SessionTokens? tokens;
  int _id = 0;
  bool _tokSent = false;
  Future<void> _lock = Future.value();

  RpmClient(this.channel, {this.tokens});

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
      final id = ++_id;
      // First request of the session carries the session token.
      final tok = !_tokSent ? tokens?.read() : null;
      _tokSent = true;
      await channel.send(
        RpmMessage({
          ...args,
          'op': op,
          'id': id,
          'tok': ?tok,
        }, body).encode(),
      );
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
        return checkResponse(resp);
      }
    });
    _lock = f.then((_) {}, onError: (_) {});
    return f;
  }

  Future<void> close() => channel.close();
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
