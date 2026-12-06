import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'blob.dart';
import 'framing.dart';
import 'noise.dart';
import 'protocol.dart';
import 'registry.dart';
import 'totp.dart';
import 'vault.dart';

/// Phone UI hooks that are not key operations. Key operations prompt through
/// [KeyVault] (BiometricPrompt bound to the Keystore op on Android).
abstract interface class KeeperUi {
  /// Yes/no confirmation (delete, pairing). Android: biometric without crypto.
  Future<bool> confirm(Prompt p);

  /// Display a phone_only secret on screen. Must not return the plaintext.
  Future<void> showSecret(Prompt p, Uint8List plaintext);

  /// User types/pastes a secret on the phone. null = cancelled.
  Future<Uint8List?> inputSecret(Prompt p);
}

/// QR payload for pairing. psk is single-use and expires.
class PairingOffer {
  final Uint8List keeperPub;
  final Uint8List psk;
  final String address;
  final String name;
  final DateTime expiresAt;
  int failedAttempts = 0;
  PairingOffer._(this.keeperPub, this.psk, this.address, this.name, this.expiresAt);

  String toQr() => jsonEncode({
        'v': 1,
        'pub': hexEncode(keeperPub),
        'psk': hexEncode(psk),
        'addr': address,
        'name': name,
      });

  static ({Uint8List pub, Uint8List psk, String addr, String name}) parseQr(
      String s) {
    final Object? j;
    try {
      j = jsonDecode(s);
    } on FormatException {
      throw const FormatException('pairing code is not valid JSON');
    }
    if (j is! Map || j['v'] != 1) {
      throw const FormatException('unsupported pairing code');
    }
    final pub = hexDecode(j['pub'] as String);
    final psk = hexDecode(j['psk'] as String);
    if (pub.length != 32 || psk.length != 32) {
      throw const FormatException('bad key length in pairing code');
    }
    return (pub: pub, psk: psk, addr: j['addr'] as String, name: j['name'] as String);
  }
}

const pairingTtl = Duration(minutes: 2);
const _maxPairFailures = 5;
const _maxLabel = 200;
const _maxNote = 200;

Uint8List _random(int n) => Uint8List.fromList(SecretKeyData.random(length: n).bytes);

/// Keeper logic. Pure Dart: the app wires in a [KeyVault], [KeeperUi], state
/// persistence and a network listener that hands connections to [serve].
class Keeper {
  final String name;
  final NoiseKeyPair staticKey;
  final KeyVault vault;
  final KeeperUi ui;
  final KeeperState state;
  final Future<void> Function(KeeperState)? onStateChanged;
  final DateTime Function() now;
  final Duration handshakeTimeout;
  final Duration idleTimeout;

  PairingOffer? _offer;
  final _lastPrompt = <String, DateTime>{};
  Future<void> _promptLock = Future.value();

  Keeper({
    required this.name,
    required this.staticKey,
    required this.vault,
    required this.ui,
    KeeperState? state,
    this.onStateChanged,
    DateTime Function()? now,
    this.handshakeTimeout = const Duration(seconds: 15),
    this.idleTimeout = const Duration(minutes: 5),
  })  : state = state ?? KeeperState(),
        now = now ?? DateTime.now;

  PairingOffer? get activeOffer =>
      (_offer != null && now().isBefore(_offer!.expiresAt)) ? _offer : null;

  /// Opens a pairing window. Replaces any previous offer.
  PairingOffer startPairing({required String address}) =>
      _offer = PairingOffer._(staticKey.pub, _random(32), address, name,
          now().add(pairingTtl));

  void cancelPairing() => _offer = null;

  Future<void> removeHost(Uint8List pub) async {
    state.hosts.remove(hexEncode(pub));
    await _persist();
  }

  Future<void> _persist() async => onStateChanged?.call(state);

  /// Serializes everything that may show UI, so a second host cannot stack a
  /// prompt behind (or in front of) one the user is looking at.
  Future<T> _exclusive<T>(Future<T> Function() f) {
    final r = _promptLock.then((_) => f());
    _promptLock = r.then((_) {}, onError: (_) {});
    return r;
  }

  /// Runs one connection to completion. Never throws; closes [conn].
  Future<void> serve(FramedConnection conn) async {
    try {
      final ch = await _accept(conn);
      if (ch == null) return;
      final (channel, host) = ch;
      await _loop(channel, host);
    } catch (_) {
      // Connection-level failure: drop silently. Nothing useful to tell an
      // unauthenticated or misbehaving peer.
    } finally {
      await conn.close();
    }
  }

  Future<(SecureChannel, TrustedHost)?> _accept(FramedConnection conn) async {
    final first = await conn.readFrame(timeout: handshakeTimeout);
    final mode = ConnectMode.fromWire(first[0]);
    final msg1 = Uint8List.sublistView(first, 1);
    switch (mode) {
      case ConnectMode.session:
        final r = await NoiseResponder.read(staticKey: staticKey, msg1: msg1);
        final host = state.hosts[hexEncode(r.remoteStatic)];
        if (host == null) return null; // unknown host: no msg2, no data
        final (m2, sess) = await r.respond();
        conn.writeFrame(m2);
        return (SecureChannel(conn, sess), host);
      case ConnectMode.pair:
        return _acceptPairing(conn, msg1);
      case null:
        return null;
    }
  }

  Future<(SecureChannel, TrustedHost)?> _acceptPairing(
      FramedConnection conn, Uint8List msg1) async {
    final offer = activeOffer;
    if (offer == null) return null;
    final r = await NoiseResponder.read(
        staticKey: staticKey, msg1: msg1, psk: offer.psk);
    final (m2, sess) = await r.respond();
    conn.writeFrame(m2);
    final ch = SecureChannel(conn, sess);
    // IKpsk2: psk knowledge is only proven once we decrypt a transport
    // message from the initiator. Nothing is trusted before that.
    final RpsMessage hello;
    try {
      hello = RpsMessage.decode(await ch.receive(timeout: handshakeTimeout));
    } catch (_) {
      if (++offer.failedAttempts >= _maxPairFailures && _offer == offer) {
        _offer = null;
      }
      return null;
    }
    final id = hello.json['id'];
    final hostName = hello.json['name'];
    if (hello.json['op'] != Op.pairHello ||
        hostName is! String ||
        hostName.isEmpty ||
        hostName.length > _maxLabel) {
      await ch.send(errorResponse(id, ErrorCode.badRequest, 'expected pair_hello').encode());
      return null;
    }
    // Single use: burn before asking, so two racing hosts cannot both pair.
    if (_offer != offer) return null;
    _offer = null;
    final ok = await _exclusive(() => ui.confirm(Prompt(
        action: PromptAction.pair, label: hostName, hostName: hostName)));
    if (!ok) {
      await ch.send(errorResponse(id, ErrorCode.denied, 'pairing declined').encode());
      return null;
    }
    final host = TrustedHost(pub: r.remoteStatic, name: hostName, pairedAt: now());
    state.hosts[host.pubHex] = host;
    await _persist();
    await ch.send(okResponse(id, {'name': name, 'version': protocolVersion}).encode());
    return (ch, host);
  }

  Future<void> _loop(SecureChannel ch, TrustedHost host) async {
    while (true) {
      final raw = await ch.receive(timeout: idleTimeout);
      final req = RpsMessage.decode(raw);
      // Host may have been revoked while connected.
      if (!state.hosts.containsKey(host.pubHex)) return;
      final id = req.json['id'];
      RpsMessage resp;
      try {
        resp = await handle(req, host);
      } on RpsError catch (e) {
        resp = errorResponse(id, e.code, e.message);
      } on VaultDenied {
        resp = errorResponse(id, ErrorCode.denied, 'denied on phone');
      } on VaultUnwrapFailed {
        resp = errorResponse(id, ErrorCode.mismatch, 'blob does not match key');
      } catch (e) {
        resp = errorResponse(id, ErrorCode.internal, 'internal error');
      }
      final enc = resp.encode();
      try {
        await ch.send(enc);
      } finally {
        enc.fillRange(0, enc.length, 0);
        resp.body.fillRange(0, resp.body.length, 0);
      }
    }
  }

  /// Handles one decoded request from an authenticated, trusted [host].
  /// Public for tests; normally reached via [serve].
  Future<RpsMessage> handle(RpsMessage req, TrustedHost host) async {
    final j = req.json;
    final id = j['id'];
    switch (j['op']) {
      case Op.ping:
        return okResponse(id, {'name': name, 'version': protocolVersion});
      case Op.create:
        return _create(id, j, req.body, host);
      case Op.reveal:
        return _reveal(id, j, req.body, host);
      case Op.totp:
        return _totp(id, j, req.body, host);
      case Op.delete:
        return _delete(id, j, host);
      default:
        throw RpsError(ErrorCode.badRequest, 'unknown op');
    }
  }

  String? _note(Map<String, dynamic> j) {
    final n = j['reason'];
    if (n == null) return null;
    if (n is! String) throw RpsError(ErrorCode.badRequest, 'bad reason');
    // Strip control chars; cap length. Still rendered as untrusted text.
    final clean = n.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ');
    return clean.length > _maxNote ? clean.substring(0, _maxNote) : clean;
  }

  EntryRecord _lookup(Map<String, dynamic> j) {
    final idHex = hexEncode(entryIdFromWire(j['entry_id']));
    final rec = state.entries[idHex];
    if (rec == null) throw RpsError(ErrorCode.unknownEntry, 'unknown entry');
    return rec;
  }

  /// Cheap checks before any prompt, so a host cannot make the user approve
  /// one entry and receive another.
  BlobHeader _checkBlob(EntryRecord rec, Uint8List blob) {
    final BlobHeader h;
    try {
      (h, _) = parseBlobHeader(blob);
    } on BlobFormatException catch (e) {
      throw RpsError(ErrorCode.badRequest, 'bad blob: ${e.message}');
    }
    if (hexEncode(h.entryId) != rec.idHex || h.type != rec.type) {
      throw RpsError(ErrorCode.mismatch, 'blob does not belong to entry');
    }
    return h;
  }

  void _rateCheck(EntryRecord rec) {
    final last = _lastPrompt[rec.idHex];
    final t = now();
    final min = Duration(seconds: rec.policy.minIntervalSeconds);
    if (last != null && t.difference(last) < min) {
      throw RpsError(ErrorCode.rateLimited,
          'try again in ${(min - t.difference(last)).inSeconds + 1}s');
    }
    _lastPrompt[rec.idHex] = t;
  }

  Future<Uint8List> _decrypt(
      EntryRecord rec, BlobHeader h, Uint8List blob, Prompt p) async {
    if (!await vault.containsKey(rec.alias)) {
      throw RpsError(ErrorCode.internal, 'key missing on phone');
    }
    final dek = await vault.open(
        rec.alias, h.wrappedDek, BlobHeader.wrapAad(rec.id), p);
    try {
      return await openBlob(blob, dek);
    } on BlobFormatException {
      throw RpsError(ErrorCode.mismatch, 'blob corrupt or tampered');
    } finally {
      dek.fillRange(0, dek.length, 0);
    }
  }

  Future<RpsMessage> _create(Object? id, Map<String, dynamic> j,
      Uint8List body, TrustedHost host) async {
    final type = typeFromWire(j['type']);
    final label = j['label'];
    if (label is! String || label.trim().isEmpty || label.length > _maxLabel) {
      throw RpsError(ErrorCode.badRequest, 'bad label');
    }
    final input = j['input'] ?? (body.isEmpty ? 'phone' : 'host');
    if (input != 'host' && input != 'phone') {
      throw RpsError(ErrorCode.badRequest, 'bad input');
    }
    var policy = Policy.defaultFor(type);
    // Host may only make policy stricter, never looser.
    if (j['release'] != null &&
        releaseFromWire(j['release']) == Release.phoneOnly) {
      policy = policy.copyWith(release: Release.phoneOnly);
    }
    final rec = EntryRecord(
      id: _random(16),
      label: label.trim(),
      type: type,
      policy: policy,
      created: now(),
      createdBy: host.pubHex,
    );
    final prompt = Prompt(
        action: PromptAction.create,
        label: rec.label,
        type: type,
        hostName: host.name,
        hostNote: _note(j));

    return _exclusive(() async {
      final Uint8List plaintext;
      if (input == 'phone') {
        final p = await ui.inputSecret(prompt);
        if (p == null) throw VaultDenied('cancelled');
        plaintext = p;
      } else {
        plaintext = body;
      }
      try {
        if (type == SecretType.totp) {
          try {
            TotpParams.parseBytes(plaintext);
          } on FormatException catch (e) {
            throw RpsError(ErrorCode.badRequest, 'bad TOTP secret: ${e.message}');
          }
        }
        await vault.createKey(rec.alias, policy.auth);
        final dek = _random(32);
        try {
          final wrapped =
              await vault.seal(rec.alias, dek, BlobHeader.wrapAad(rec.id), prompt);
          final blob = await sealBlob(
              entryId: rec.id,
              type: type,
              wrappedDek: wrapped,
              dek: dek,
              plaintext: plaintext);
          state.entries[rec.idHex] = rec;
          await _persist();
          return okResponse(
              id,
              {
                'entry_id': rec.idHex,
                'type': typeToWire(type),
                'release': releaseToWire(policy.release),
              },
              blob);
        } catch (_) {
          await vault.deleteKey(rec.alias);
          rethrow;
        } finally {
          dek.fillRange(0, 32, 0);
        }
      } finally {
        if (input == 'phone') plaintext.fillRange(0, plaintext.length, 0);
      }
    });
  }

  Future<RpsMessage> _reveal(Object? id, Map<String, dynamic> j,
      Uint8List blob, TrustedHost host) async {
    final rec = _lookup(j);
    final mode = revealModeFromWire(j['mode'] ?? 'host');
    final h = _checkBlob(rec, blob);
    if (rec.type == SecretType.totp && mode == RevealMode.host) {
      throw RpsError(ErrorCode.policy, 'TOTP seeds never leave the phone; use totp');
    }
    final toPhone = mode == RevealMode.phone || rec.policy.release == Release.phoneOnly;
    final prompt = Prompt(
        action: toPhone ? PromptAction.showOnPhone : PromptAction.reveal,
        label: rec.label,
        type: rec.type,
        hostName: host.name,
        hostNote: _note(j));
    return _exclusive(() async {
      _rateCheck(rec);
      final pt = await _decrypt(rec, h, blob, prompt);
      if (!toPhone) return okResponse(id, {'shown_on_phone': false}, pt);
      try {
        await ui.showSecret(prompt, pt);
      } finally {
        pt.fillRange(0, pt.length, 0);
      }
      return okResponse(id, {
        'shown_on_phone': true,
        'release': releaseToWire(rec.policy.release),
      });
    });
  }

  Future<RpsMessage> _totp(Object? id, Map<String, dynamic> j, Uint8List blob,
      TrustedHost host) async {
    final rec = _lookup(j);
    if (rec.type != SecretType.totp) {
      throw RpsError(ErrorCode.badRequest, 'entry is not a TOTP seed');
    }
    final h = _checkBlob(rec, blob);
    final prompt = Prompt(
        action: PromptAction.totp,
        label: rec.label,
        type: rec.type,
        hostName: host.name,
        hostNote: _note(j));
    return _exclusive(() async {
      _rateCheck(rec);
      final pt = await _decrypt(rec, h, blob, prompt);
      try {
        final code = await totpAt(TotpParams.parseBytes(pt), now());
        return okResponse(id, {'code': code.code, 'valid_for': code.validForSeconds});
      } on FormatException {
        throw RpsError(ErrorCode.internal, 'stored TOTP secret unreadable');
      } finally {
        pt.fillRange(0, pt.length, 0);
      }
    });
  }

  Future<RpsMessage> _delete(
      Object? id, Map<String, dynamic> j, TrustedHost host) async {
    final rec = _lookup(j);
    final prompt = Prompt(
        action: PromptAction.delete,
        label: rec.label,
        type: rec.type,
        hostName: host.name,
        hostNote: _note(j));
    return _exclusive(() async {
      if (!await ui.confirm(prompt)) throw VaultDenied();
      await vault.deleteKey(rec.alias);
      state.entries.remove(rec.idHex);
      _lastPrompt.remove(rec.idHex);
      await _persist();
      return okResponse(id);
    });
  }
}
