import 'dart:typed_data';

import 'framing.dart';
import 'noise.dart';
import 'protocol.dart';

/// Host-side request/response client over an established [SecureChannel].
/// One request in flight at a time (the keeper handles them sequentially).
class RpmClient {
  final SecureChannel channel;
  int _id = 0;
  Future<void> _lock = Future.value();

  RpmClient(this.channel);

  /// Connects as an already-paired host (Noise_IK).
  static Future<RpmClient> connect(
    FramedConnection conn, {
    required NoiseKeyPair hostKey,
    required Uint8List keeperPub,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    return RpmClient(
      await clientHandshake(
        conn,
        hostKey: hostKey,
        keeperPub: keeperPub,
        timeout: timeout,
      ),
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
  }) async {
    final c = RpmClient(
      await clientHandshake(
        conn,
        hostKey: hostKey,
        keeperPub: keeperPub,
        psk: psk,
        pskFromCode: pskFromCode,
      ),
    );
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
      if (onMatchCode != null) {
        onMatchCode(await requestMatchCode(channel.handshakeHash, id));
      }
      await channel.send(
        RpmMessage({'op': op, 'id': id, ...args}, body).encode(),
      );
      final resp = RpmMessage.decode(await channel.receive(timeout: timeout));
      if (resp.json['id'] != id) {
        throw ProtocolException('response id mismatch');
      }
      return checkResponse(resp);
    });
    _lock = f.then((_) {}, onError: (_) {});
    return f;
  }

  Future<void> close() => channel.close();
}
