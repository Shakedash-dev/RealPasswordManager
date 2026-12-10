import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'audit.dart';
import 'blob.dart';
import 'framing.dart';
import 'hpke.dart';
import 'noise.dart';
import 'pair_code.dart';
import 'protocol.dart';
import 'recovery.dart';
import 'registry.dart';
import 'relay.dart';
import 'totp.dart';
import 'vault.dart';

/// Phone UI hooks that are not key operations. Key operations prompt through
/// [KeyVault] (BiometricPrompt bound to the Keystore op on Android).
abstract interface class KeeperUi {
  /// Yes/no confirmation (delete, pairing). Android: biometric without crypto.
  Future<bool> confirm(Prompt p);

  /// Display a phone_only secret on screen. Must not return the plaintext.
  Future<void> showSecret(Prompt p, Uint8List plaintext);

  /// Ask the user which of [choices] the computer is showing for [p].
  /// Returns the one they tapped, or null if they cancelled. Must not mark
  /// which choice is right.
  Future<String?> pickCode(Prompt p, List<String> choices);
}

/// Digits in the per-request number shown on the computer.
const requestCodeDigits = 2;

/// Numbers the phone offers; one is the computer's.
const requestCodeChoices = 3;

/// QR payload for pairing. psk is single-use and expires.
class PairingOffer {
  final Uint8List keeperPub;
  final Uint8List psk;
  final String address;
  final String name;
  final DateTime expiresAt;

  /// Manual fallback: 16-character code typed on the computer together with
  /// [address]. See pair_code.dart.
  final String code;
  int failedAttempts = 0;
  PairingOffer._(
    this.keeperPub,
    this.psk,
    this.address,
    this.name,
    this.expiresAt,
    this.code,
  );

  String toQr() => jsonEncode({
    'v': 1,
    'pub': hexEncode(keeperPub),
    'psk': hexEncode(psk),
    'addr': address,
    'name': name,
  });

  static ({Uint8List pub, Uint8List psk, String addr, String name}) parseQr(
    String s,
  ) {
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
    return (
      pub: pub,
      psk: psk,
      addr: j['addr'] as String,
      name: j['name'] as String,
    );
  }
}

const pairingTtl = Duration(minutes: 2);
const _maxPairFailures = 5;
const _maxLabel = 200;
const _maxNote = 200;

/// Per-host limits against prompt spamming by a compromised computer.
/// Owner's decision (Dec 2026): no lockout after denials by default
/// ([denialsBeforeLockout] 0 = off) and a 10x looser flood guard.
class KeeperLimits {
  final int promptsPerHostPerMinute;
  final int denialsBeforeLockout;
  final Duration lockout;
  const KeeperLimits({
    this.promptsPerHostPerMinute = 100,
    this.denialsBeforeLockout = 0,
    this.lockout = const Duration(minutes: 5),
  });
}

class _HostRate {
  final prompts = <DateTime>[];
}

/// Tokens handed out and not yet used, per host. More than one so that two
/// sessions racing from the same computer (app and CLI) do not look like a
/// copy.
const _maxPendingTokens = 4;

Uint8List _random(int n) =>
    Uint8List.fromList(SecretKeyData.random(length: n).bytes);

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
  final KeeperLimits limits;
  final void Function(AuditEvent)? onAudit;

  /// Unexpected exceptions while handling a request. The host only gets
  /// "internal error"; the app logs the details here.
  final void Function(Object error, StackTrace stack)? onInternalError;

  /// This phone only listens while its app is open (iPhone): the computer
  /// is told (`wake: open` in the pairing and ping answers) so it waits
  /// longer, asks the user to open the app, and has the relay cache its
  /// messages until the app picks them up.
  final bool wakesOnOpen;

  PairingOffer? _offer;
  final _hostListeners = <Future<void> Function()>[];
  final _lastPrompt = <String, DateTime>{};
  final _hostRates = <String, _HostRate>{};
  Future<void> _promptLock = Future.value();
  HpkeKeyPair? _restoreKey;
  DateTime? _restoreUntil;

  /// How long a restore session stays open after the phrase is entered.
  static const restoreWindow = Duration(minutes: 30);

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
    this.limits = const KeeperLimits(),
    this.onAudit,
    this.onInternalError,
    this.wakesOnOpen = false,
  }) : state = state ?? KeeperState(),
       now = now ?? DateTime.now;

  PairingOffer? get activeOffer =>
      (_offer != null && now().isBefore(_offer!.expiresAt)) ? _offer : null;

  /// Opens a pairing window. Replaces any previous offer.
  PairingOffer startPairing({required String address}) =>
      _offer = PairingOffer._(
        staticKey.pub,
        _random(32),
        address,
        name,
        now().add(pairingTtl),
        pairCodeFromBytes(_random(10)),
      );

  /// Relay pairing: the computer showed an invite (QR or typed code). The
  /// psk comes from that code instead of from this phone. Replaces any
  /// previous offer. Same TTL, attempt limit and confirmation.
  Future<PairingOffer> acceptInvite(PairInvite invite) async =>
      _offer = PairingOffer._(
        staticKey.pub,
        await invite.psk(),
        invite.relay,
        name,
        now().add(pairingTtl),
        invite.code,
      );

  void cancelPairing() => _offer = null;

  /// Called (and awaited) whenever the set of trusted hosts changes, before
  /// the pairing result is sent. The relay listener uses it to subscribe to a
  /// new host's topic before that host can send its first request.
  void addHostsListener(Future<void> Function() f) => _hostListeners.add(f);
  void removeHostsListener(Future<void> Function() f) =>
      _hostListeners.remove(f);

  Future<void> _hostsChanged() async {
    for (final f in _hostListeners.toList()) {
      try {
        await f();
      } catch (_) {}
    }
  }

  Future<void> removeHost(Uint8List pub) async {
    state.hosts.remove(hexEncode(pub));
    await _persist();
    await _hostsChanged();
  }

  Future<void> _persist() async => onStateChanged?.call(state);

  void _audit(
    String action,
    String outcome, {
    TrustedHost? host,
    Uint8List? hostKey,
    String? label,
    String? entryId,
    String? detail,
  }) {
    onAudit?.call(
      AuditEvent(
        time: now(),
        action: action,
        outcome: outcome,
        host: host?.name,
        hostKey: hexEncode(host?.pub ?? hostKey ?? const <int>[])
            .padRight(16)
            .substring(0, 16)
            .trim(),
        label: label,
        entryId: entryId,
        detail: detail,
      ),
    );
  }

  /// Sets the recovery public key (from the phrase made at setup). Required
  /// before any entry can be created; cannot be cleared, and cannot be
  /// replaced by a different key (older entries would no longer be covered).
  Future<void> setRecoveryKey(Uint8List pub) async {
    if (pub.length != 32) throw ArgumentError('bad recovery key');
    final cur = state.recoveryPub;
    if (cur != null) {
      if (_eq(cur, pub)) return;
      throw StateError('a different recovery phrase is already set');
    }
    state.recoveryPub = Uint8List.fromList(pub);
    _audit('recovery', 'enabled', detail: await recoveryFingerprint(pub));
    await _persist();
  }

  /// Restore onto a new phone: the user typed the phrase here. Holds the
  /// recovery PRIVATE key in memory only, for [restoreWindow] or until
  /// [endRestore], so a computer with the blobs can re-key them onto this
  /// phone (`restore` op). Also sets the recovery public key.
  Future<void> beginRestore(HpkeKeyPair key) async {
    await setRecoveryKey(key.pk);
    endRestore();
    _restoreKey = HpkeKeyPair(Uint8List.fromList(key.sk), key.pk);
    _restoreUntil = now().add(restoreWindow);
    _audit('restore', 'started');
  }

  /// Wipes the recovery private key from memory.
  void endRestore() {
    final k = _restoreKey;
    if (k == null) return;
    wipe(k.sk);
    _restoreKey = null;
    _restoreUntil = null;
    _audit('restore', 'ended');
  }

  bool get restoring {
    if (_restoreKey != null && !now().isBefore(_restoreUntil!)) endRestore();
    return _restoreKey != null;
  }

  /// Lifts per-host lockouts (user action on the phone).
  Future<void> clearLockouts() async {
    _hostRates.clear();
    for (final h in state.hosts.values) {
      h.denials = 0;
      h.lockedUntil = null;
    }
    await _persist();
  }

  /// Remaining lockout for [host], or null.
  Duration? lockoutFor(Uint8List hostPub) {
    if (limits.denialsBeforeLockout <= 0) return null;
    final until = state.hosts[hexEncode(hostPub)]?.lockedUntil;
    if (until == null) return null;
    final d = until.difference(now());
    return d.isNegative ? null : d;
  }

  void _hostGate(TrustedHost host) {
    final r = _hostRates.putIfAbsent(host.pubHex, _HostRate.new);
    final t = now();
    final until = host.lockedUntil;
    if (limits.denialsBeforeLockout > 0 && until != null && t.isBefore(until)) {
      throw RpmError(
        ErrorCode.rateLimited,
        'too many denied requests; ${host.name} is paused for ${until.difference(t).inSeconds + 1}s',
      );
    }
    r.prompts.removeWhere((p) => t.difference(p) >= const Duration(minutes: 1));
    if (r.prompts.length >= limits.promptsPerHostPerMinute) {
      throw RpmError(
        ErrorCode.rateLimited,
        'too many requests from ${host.name}; wait a minute',
      );
    }
    r.prompts.add(t);
  }

  /// Runs a prompting operation under the global prompt lock with host
  /// limits applied, and counts denials toward a lockout.
  ///
  /// With [code], the user first picks the computer's number on the phone
  /// (see [_codeGate]).
  Future<T> _guarded<T>(
    TrustedHost host,
    EntryRecord? rec,
    Future<T> Function() f, {
    Prompt? code,
  }) => _exclusive(() async {
    _hostGate(host);
    if (rec != null) _rateCheck(rec);
    try {
      if (code != null) await _codeGate(code, host);
      final v = await f();
      if (host.denials != 0) {
        host.denials = 0;
        await _persist();
      }
      return v;
    } on VaultDenied {
      if (limits.denialsBeforeLockout > 0) {
        if (++host.denials >= limits.denialsBeforeLockout) {
          host.denials = 0;
          host.lockedUntil = now().add(limits.lockout);
        }
        await _persist();
      }
      rethrow;
    }
  });

  /// Checks the session token the computer presented with its first request
  /// in a session and returns a fresh one for it to keep. A token that is
  /// neither the current one nor one handed out since means a copy of the
  /// computer's files is in use: the host is blocked for good (both copies,
  /// since they are indistinguishable) and the user is told to re-pair.
  ///
  /// For an [early] request (first handshake message, which a recording
  /// could replay) a bad token is not taken as a copy: the request is sent
  /// back to be repeated in the session, where the check counts.
  Future<String> _ratchet(
    TrustedHost host,
    Object? presented, {
    bool early = false,
  }) async {
    if (host.cloned) throw _clonedError(host);
    bool isIn(String? t) =>
        t != null && presented is String && _eqStr(t, presented);
    final pendingHit = host.pending.where(isIn).firstOrNull;
    if (pendingHit != null) {
      host.token = pendingHit;
      host.pending.clear();
    } else if (host.token == null && presented == null) {
      // Paired before the ratchet existed, or never stored its first token:
      // start it now.
    } else if (!isIn(host.token)) {
      if (early) {
        throw RpmError(ErrorCode.earlyRefused, 'send it in the session');
      }
      host.cloned = true;
      host.pending.clear();
      await _persist();
      _audit('clone', 'suspected', host: host);
      throw _clonedError(host);
    }
    // Presenting the current token is fine: the computer may have missed
    // or not saved the last answer. A copy doing this is caught when the
    // other side uses its token.
    final next = hexEncode(_random(16));
    host.pending.add(next);
    if (host.pending.length > _maxPendingTokens) host.pending.removeAt(0);
    await _persist();
    return next;
  }

  RpmError _clonedError(TrustedHost h) => RpmError(
    ErrorCode.cloned,
    'this phone blocked ${h.name}: its key was used from a copy of this '
    "computer's files. Remove it on the phone and pair again",
  );

  String? _lastCode;

  /// The last code issued. Tests only: lets a software phone "read" the
  /// computer's screen.
  String? get debugLastCode => _lastCode;

  /// The phone makes a fresh random 2-digit number, sends it to the
  /// computer inside the encrypted channel, and offers it on the phone among
  /// two other random numbers in random order (as Google sign-in does). The
  /// user taps the one their computer shows, then approves with the
  /// fingerprint. A request injected by other software on the computer gets
  /// its own number, which is not the one on the user's screen. One try:
  /// a wrong pick or cancel = denied. Owner's decision, Dec 2026 (replaces
  /// typing a 4-digit code): someone tapping without looking passes 1 in 3.
  Future<void> _codeGate(Prompt p, TrustedHost host) async {
    final picked = <String>[];
    while (picked.length < requestCodeChoices) {
      final c = _randomNumber();
      if (!picked.contains(c)) picked.add(c);
    }
    final code = picked.first;
    _lastCode = code;
    final send = Zone.current[#rpmSendCode] as Future<void> Function(String)?;
    await send?.call(code);
    final choices = _shuffled(picked);
    final tapped = await ui.pickCode(p, choices);
    if (tapped == null) throw VaultDenied('cancelled');
    if (_eq(utf8.encode(tapped.trim()), utf8.encode(code))) {
      p.code = code;
      return;
    }
    _audit('code', 'wrong', host: host, label: p.label);
    throw VaultDenied('wrong number');
  }

  /// Uniform 00..99 (bytes >= 200 are redrawn: 256 is not a multiple of 100).
  static String _randomNumber() {
    while (true) {
      final b = _random(1)[0];
      if (b < 200) return (b % 100).toString().padLeft(requestCodeDigits, '0');
    }
  }

  /// Fisher-Yates with the secure generator.
  static List<String> _shuffled(List<String> xs) {
    final out = [...xs];
    for (var i = out.length - 1; i > 0; i--) {
      int j;
      do {
        j = _random(1)[0];
      } while (j >= 256 - 256 % (i + 1));
      j %= i + 1;
      final t = out[i];
      out[i] = out[j];
      out[j] = t;
    }
    return out;
  }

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
      final (channel, host, early) = ch;
      await _loop(channel, host, early: early);
    } catch (_) {
      // Connection-level failure: drop silently. Nothing useful to tell an
      // unauthenticated or misbehaving peer.
    } finally {
      await conn.close();
    }
  }

  /// First handshake messages seen recently (their ephemeral key), so a
  /// recorded one cannot replay its early request.
  final _seenEarly = <String, DateTime>{};

  /// How far an early request's timestamp may be from this phone's clock.
  static const earlyWindow = Duration(minutes: 5);

  /// The request carried in the first handshake message, if it may be
  /// served: allowed op, fresh timestamp, not seen before. Otherwise an
  /// error answer that makes the computer send it again normally.
  RpmMessage? _earlyCheck(RpmMessage m, Uint8List msg1) {
    final ts = m.json['ts'];
    final t = now();
    _seenEarly.removeWhere((_, at) => t.difference(at) > earlyWindow * 2);
    final eph = hexEncode(msg1.sublist(0, 32));
    final fresh =
        ts is int &&
        DateTime.fromMillisecondsSinceEpoch(
              ts,
              isUtc: true,
            ).difference(t).abs() <=
            earlyWindow;
    final ok =
        fresh &&
        earlyOps.contains(m.json['op']) &&
        !_seenEarly.containsKey(eph);
    _seenEarly[eph] = t;
    if (ok) return null;
    return errorResponse(
      m.json['id'],
      ErrorCode.earlyRefused,
      'send it in the session',
    );
  }

  Future<(SecureChannel, TrustedHost, RpmMessage?)?> _accept(
    FramedConnection conn,
  ) async {
    final first = await conn.readFrame(timeout: handshakeTimeout);
    final mode = ConnectMode.fromWire(first[0]);
    final msg1 = Uint8List.sublistView(first, 1);
    switch (mode) {
      case ConnectMode.session:
        final r = await NoiseResponder.read(staticKey: staticKey, msg1: msg1);
        final host = state.hosts[hexEncode(r.remoteStatic)];
        if (host == null) {
          // Unknown host: no msg2, no data.
          _audit('connect', 'rejected_unknown_host', hostKey: r.remoteStatic);
          return null;
        }
        final (m2, sess) = await r.respond();
        conn.writeFrame(m2);
        final ch = SecureChannel(conn, sess);
        RpmMessage? early;
        if (r.payload1.isNotEmpty) {
          early = RpmMessage.decode(r.payload1);
          final refuse = _earlyCheck(early, msg1);
          if (refuse != null) {
            await ch.send(refuse.encode());
            early = null;
          }
        }
        return (ch, host, early);
      case ConnectMode.pair:
        final offer = activeOffer;
        if (offer == null) return null;
        return _acceptPairing(conn, msg1, offer, offer.psk);
      case ConnectMode.pubRequest:
        // Only while a code is on screen; otherwise behave like a closed door.
        if (activeOffer != null && msg1.isEmpty) conn.writeFrame(staticKey.pub);
        return null;
      case ConnectMode.pairCode:
        final offer = activeOffer;
        if (offer == null) return null;
        return _acceptPairing(conn, msg1, offer, await pairCodePsk(offer.code));
      case null:
        return null;
    }
  }

  Future<(SecureChannel, TrustedHost, RpmMessage?)?> _acceptPairing(
    FramedConnection conn,
    Uint8List msg1,
    PairingOffer offer,
    Uint8List psk,
  ) async {
    final r = await NoiseResponder.read(
      staticKey: staticKey,
      msg1: msg1,
      psk: psk,
    );
    final (m2, sess) = await r.respond();
    conn.writeFrame(m2);
    final ch = SecureChannel(conn, sess);
    // IKpsk2: psk knowledge is only proven once we decrypt a transport
    // message from the initiator. Nothing is trusted before that.
    final RpmMessage hello;
    try {
      hello = RpmMessage.decode(await ch.receive(timeout: handshakeTimeout));
    } catch (_) {
      _audit('pair', 'bad_psk', hostKey: r.remoteStatic);
      if (++offer.failedAttempts >= _maxPairFailures && _offer == offer) {
        _offer = null;
      }
      return null;
    }
    final id = hello.json['id'];
    final hostName = hello.json['name'];
    final relayArg = hello.json['relay'];
    if (hello.json['op'] != Op.pairHello ||
        hostName is! String ||
        hostName.isEmpty ||
        hostName.length > _maxLabel ||
        (relayArg != null &&
            (relayArg is! Map ||
                !isRelayTopic(relayArg['h2k']) ||
                !isRelayTopic(relayArg['k2h']) ||
                relayArg['h2k'] == relayArg['k2h']))) {
      await ch.send(
        errorResponse(id, ErrorCode.badRequest, 'expected pair_hello').encode(),
      );
      return null;
    }
    // Single use: burn before asking, so two racing hosts cannot both pair.
    if (_offer != offer) return null;
    _offer = null;
    final ok = await _exclusive(
      () async => ui.confirm(
        Prompt(action: PromptAction.pair, label: hostName, hostName: hostName),
      ),
    );
    if (!ok) {
      _audit('pair', 'denied', hostKey: r.remoteStatic, label: hostName);
      await ch.send(
        errorResponse(id, ErrorCode.denied, 'pairing declined').encode(),
      );
      return null;
    }
    final relay = hello.json['relay'];
    String? relayIn, relayOut;
    if (relay is Map) {
      relayIn = relay['h2k'] as String?;
      relayOut = relay['k2h'] as String?;
    }
    final first = hexEncode(_random(16));
    final host = TrustedHost(
      pub: r.remoteStatic,
      name: hostName,
      pairedAt: now(),
      relayIn: relayIn,
      relayOut: relayOut,
      pending: [first],
    );
    state.hosts[host.pubHex] = host;
    _audit('pair', 'approved', host: host);
    await _persist();
    await _hostsChanged();
    await ch.send(
      okResponse(id, {
        'name': name,
        'version': protocolVersion,
        'next': first,
        if (wakesOnOpen) 'wake': 'open',
      }).encode(),
    );
    return (ch, host, null);
  }

  Future<void> _loop(
    SecureChannel ch,
    TrustedHost host, {
    RpmMessage? early,
  }) async {
    var first = true;
    while (true) {
      final fromEarly = early != null;
      final req =
          early ?? RpmMessage.decode(await ch.receive(timeout: idleTimeout));
      early = null;
      // Host may have been revoked while connected.
      if (!state.hosts.containsKey(host.pubHex)) return;
      final id = req.json['id'];
      final op = req.json['op'];
      String? next;
      if (first) {
        first = false;
        try {
          next = await _ratchet(host, req.json['tok'], early: fromEarly);
        } on RpmError catch (e) {
          await ch.send(errorResponse(id, e.code, e.message).encode());
          if (e.code == ErrorCode.earlyRefused) {
            first = true; // the computer sends it again in the session
            continue;
          }
          return;
        }
      } else if (host.cloned) {
        return;
      }
      // Resolve the label before handling: delete removes the record.
      final eid = req.json['entry_id'];
      final label =
          (eid is String ? state.entries[eid]?.label : null) ??
          ((op == Op.wrap || op == Op.restore) && req.json['label'] is String
              ? req.json['label'] as String
              : null);
      RpmMessage resp;
      try {
        resp = await handle(
          req,
          host,
          sendCode: (code) =>
              ch.send(RpmMessage({'id': id, 'code': code}).encode()),
        );
      } on RpmError catch (e) {
        resp = errorResponse(id, e.code, e.message);
      } on VaultDenied {
        resp = errorResponse(id, ErrorCode.denied, 'denied on phone');
      } on VaultUnwrapFailed {
        resp = errorResponse(id, ErrorCode.mismatch, 'blob does not match key');
      } catch (e, st) {
        onInternalError?.call(e, st);
        resp = errorResponse(
          id,
          ErrorCode.internal,
          'internal error (${e.runtimeType})',
        );
      }
      final err = resp.json['error'];
      // The phone_only refusal of unwrap is routing (the host retries with
      // reveal, which is audited), not an event.
      final routing =
          op == Op.unwrap && err is Map && err['message'] == 'phone_only';
      if (op != Op.ping && !routing) {
        final ok = resp.json['ok'] == true;
        // Audit names predate the wrap/unwrap ops; keep them stable.
        _audit(
          switch (op) {
            Op.wrap => 'create',
            Op.unwrap => 'reveal',
            Op.reveal => 'show',
            _ => '$op',
          },
          ok ? 'approved' : (err is Map ? '${err['code']}' : 'error'),
          host: host,
          label: label,
          entryId: ok && op == Op.wrap
              ? resp.json['entry_id'] as String?
              : (eid is String ? eid : null),
          detail: ok ? null : (err is Map ? '${err['message']}' : null),
        );
      }
      if (next != null) resp.json['next'] = next;
      final enc = resp.encode();
      try {
        await ch.send(enc);
      } finally {
        wipe(enc);
        wipe(resp.body);
      }
    }
  }

  /// Handles one decoded request from an authenticated, trusted [host].
  /// Public for tests; normally reached via [serve].
  ///
  /// [sendCode] delivers the per-request code to the computer, inside the
  /// encrypted channel, before the phone asks the user to type it.
  Future<RpmMessage> handle(
    RpmMessage req,
    TrustedHost host, {
    Future<void> Function(String code)? sendCode,
  }) =>
      runZoned(() => _handle(req, host), zoneValues: {#rpmSendCode: sendCode});

  Future<RpmMessage> _handle(RpmMessage req, TrustedHost host) async {
    final j = req.json;
    final id = j['id'];
    switch (j['op']) {
      case Op.ping:
        return okResponse(id, {
          'name': name,
          'version': protocolVersion,
          if (wakesOnOpen) 'wake': 'open',
          'recovery_pub': state.recoveryPub == null
              ? null
              : hexEncode(state.recoveryPub!),
          'restoring': restoring,
          'recovery': state.recoveryPub == null
              ? null
              : await recoveryFingerprint(state.recoveryPub!),
        });
      case Op.wrap:
        return _wrap(id, j, req.body, host);
      case Op.unwrap:
        return _unwrap(id, j, req.body, host);
      case Op.reveal:
        return _reveal(id, j, req.body, host);
      case Op.addRecovery:
        return _addRecovery(id, j, req.body, host);
      case Op.restore:
        return _restore(id, j, req.body, host);
      case Op.totp:
        return _totp(id, j, req.body, host);
      case Op.delete:
        return _delete(id, j, host);
      default:
        throw RpmError(ErrorCode.badRequest, 'unknown op');
    }
  }

  String? _note(Map<String, dynamic> j) {
    final n = j['reason'];
    if (n == null) return null;
    if (n is! String) throw RpmError(ErrorCode.badRequest, 'bad reason');
    // Strip control chars; cap length. Still rendered as untrusted text.
    final clean = n.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ');
    return clean.length > _maxNote ? clean.substring(0, _maxNote) : clean;
  }

  EntryRecord _lookup(Map<String, dynamic> j) {
    final idHex = hexEncode(entryIdFromWire(j['entry_id']));
    final rec = state.entries[idHex];
    if (rec == null) throw RpmError(ErrorCode.unknownEntry, 'unknown entry');
    return rec;
  }

  /// Cheap checks before any prompt, so a host cannot make the user approve
  /// one entry and receive another.
  BlobHeader _checkBlob(EntryRecord rec, Uint8List blob) {
    final BlobHeader h;
    try {
      (h, _) = parseBlobHeader(blob);
    } on BlobFormatException catch (e) {
      throw RpmError(ErrorCode.badRequest, 'bad blob: ${e.message}');
    }
    if (hexEncode(h.entryId) != rec.idHex || h.type != rec.type) {
      throw RpmError(ErrorCode.mismatch, 'blob does not belong to entry');
    }
    return h;
  }

  void _rateCheck(EntryRecord rec) {
    final last = _lastPrompt[rec.idHex];
    final t = now();
    final min = Duration(seconds: rec.policy.minIntervalSeconds);
    if (last != null && t.difference(last) < min) {
      throw RpmError(
        ErrorCode.rateLimited,
        'try again in ${(min - t.difference(last)).inSeconds + 1}s',
      );
    }
    _lastPrompt[rec.idHex] = t;
  }

  /// Unwraps the entry's DEK (one biometric). Caller wipes it.
  Future<Uint8List> _unwrapDek(EntryRecord rec, BlobHeader h, Prompt p) async {
    if (!await vault.containsKey(rec.alias)) {
      throw RpmError(ErrorCode.internal, 'key missing on phone');
    }
    final raw = await vault.open(
      rec.alias,
      rec.wrappedDek ?? h.wrappedDek,
      BlobHeader.wrapAad(rec.id),
      p,
    );
    final dek = Uint8List.fromList(raw);
    wipe(raw);
    return dek;
  }

  Future<Uint8List> _decrypt(
    EntryRecord rec,
    BlobHeader h,
    Uint8List blob,
    Prompt p,
  ) async {
    final dek = await _unwrapDek(rec, h, p);
    try {
      return await openBlob(blob, dek);
    } on BlobFormatException {
      throw RpmError(ErrorCode.mismatch, 'blob corrupt or tampered');
    } finally {
      wipe(dek);
    }
  }

  /// New entry. The host made the DEK and encrypts the secret itself; the
  /// phone creates the entry's Keystore key, wraps the DEK with it (one
  /// biometric) and returns the wrapped DEK plus, if recovery is on, the
  /// recovery public key for the host to add its own wrap.
  Future<RpmMessage> _wrap(
    Object? id,
    Map<String, dynamic> j,
    Uint8List dek,
    TrustedHost host,
  ) async {
    final type = typeFromWire(j['type']);
    final label = j['label'];
    if (label is! String || label.trim().isEmpty || label.length > _maxLabel) {
      throw RpmError(ErrorCode.badRequest, 'bad label');
    }
    if (dek.length != 32) {
      throw RpmError(ErrorCode.badRequest, 'body must be a 32-byte key');
    }
    if (state.recoveryPub == null) {
      throw RpmError(
        ErrorCode.policy,
        'set up the recovery phrase on the phone first',
      );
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
      hostNote: _note(j),
    );

    return _guarded(host, null, () async {
      await vault.createKey(rec.alias, policy.auth);
      try {
        final wrapped = await vault.seal(
          rec.alias,
          dek,
          BlobHeader.wrapAad(rec.id),
          prompt,
        );
        state.entries[rec.idHex] = rec;
        await _persist();
        return okResponse(id, {
          'entry_id': rec.idHex,
          'type': typeToWire(type),
          'release': releaseToWire(policy.release),
          'recovery_pub': hexEncode(state.recoveryPub!),
        }, Uint8List.fromList(wrapped));
      } catch (_) {
        await vault.deleteKey(rec.alias);
        rethrow;
      }
    }, code: prompt);
  }

  /// Host-side reveal: after approval, returns the entry's DEK; the host
  /// decrypts its own blob. Only the blob header is needed. Refused for
  /// TOTP seeds (the phone computes codes) and phone_only entries (the host
  /// then asks for `reveal`, which shows it on the phone), before any prompt.
  Future<RpmMessage> _unwrap(
    Object? id,
    Map<String, dynamic> j,
    Uint8List header,
    TrustedHost host,
  ) async {
    final rec = _lookup(j);
    final h = _checkBlob(rec, header);
    if (rec.type == SecretType.totp) {
      throw RpmError(
        ErrorCode.policy,
        'TOTP seeds never leave the phone; use totp',
      );
    }
    if (rec.policy.release == Release.phoneOnly) {
      throw RpmError(ErrorCode.policy, 'phone_only');
    }
    final prompt = Prompt(
      action: PromptAction.reveal,
      label: rec.label,
      type: rec.type,
      hostName: host.name,
      hostNote: _note(j),
    );
    return _guarded(host, rec, () async {
      final dek = await _unwrapDek(rec, h, prompt);
      return okResponse(id, {}, dek); // serve() wipes the body once sent
    }, code: prompt);
  }

  /// Phone-side display: the phone decrypts the blob and shows it; nothing
  /// is returned to the host.
  Future<RpmMessage> _reveal(
    Object? id,
    Map<String, dynamic> j,
    Uint8List blob,
    TrustedHost host,
  ) async {
    final rec = _lookup(j);
    final h = _checkBlob(rec, blob);
    final prompt = Prompt(
      action: PromptAction.showOnPhone,
      label: rec.label,
      type: rec.type,
      hostName: host.name,
      hostNote: _note(j),
    );
    return _guarded(host, rec, () async {
      final pt = await _decrypt(rec, h, blob, prompt);
      try {
        await ui.showSecret(prompt, pt);
      } finally {
        wipe(pt);
      }
      return okResponse(id, {
        'shown_on_phone': true,
        'release': releaseToWire(rec.policy.release),
      });
    }, code: prompt);
  }

  /// Older entry, made before the recovery phrase existed: after approval,
  /// returns HPKE(recovery_pub, DEK) for the host to keep next to the blob.
  /// The DEK stays on the phone, so this works for TOTP and phone_only too.
  Future<RpmMessage> _addRecovery(
    Object? id,
    Map<String, dynamic> j,
    Uint8List header,
    TrustedHost host,
  ) async {
    final rec = _lookup(j);
    final h = _checkBlob(rec, header);
    final rp = state.recoveryPub;
    if (rp == null) {
      throw RpmError(
        ErrorCode.policy,
        'set up the recovery phrase on the phone first',
      );
    }
    final prompt = Prompt(
      action: PromptAction.addRecovery,
      label: rec.label,
      type: rec.type,
      hostName: host.name,
      hostNote: _note(j),
    );
    return _guarded(host, null, () async {
      final dek = await _unwrapDek(rec, h, prompt);
      try {
        return okResponse(
          id,
          {},
          await recoveryWrapDek(rp, rec.id, rec.type, rec.policy.release, dek),
        );
      } finally {
        wipe(dek);
      }
    });
  }

  /// Restore session only (the user typed the phrase on THIS phone): opens
  /// the entry's recovery wrap with the in-memory recovery key and wraps the
  /// DEK under a new Keystore key (one biometric). Type, label and policy
  /// come from the computer, and the prompt shows them for the user to check.
  /// Not subject to the per-minute host limit: the phone started this.
  Future<RpmMessage> _restore(
    Object? id,
    Map<String, dynamic> j,
    Uint8List recoveryWrap,
    TrustedHost host,
  ) async {
    if (!restoring) {
      throw RpmError(
        ErrorCode.policy,
        'not restoring: enter the recovery phrase on the phone first',
      );
    }
    final entryId = entryIdFromWire(j['entry_id']);
    if (state.entries.containsKey(hexEncode(entryId))) {
      throw RpmError(ErrorCode.badRequest, 'exists');
    }
    final type = typeFromWire(j['type']);
    final label = j['label'];
    if (label is! String || label.trim().isEmpty || label.length > _maxLabel) {
      throw RpmError(ErrorCode.badRequest, 'bad label');
    }
    var policy = Policy.defaultFor(type);
    if (j['release'] != null &&
        releaseFromWire(j['release']) == Release.phoneOnly) {
      policy = policy.copyWith(release: Release.phoneOnly);
    }
    Uint8List dek;
    try {
      dek = await hpkeOpen(
        _restoreKey!,
        recoveryInfo,
        recoveryAad(entryId, type, policy.release),
        recoveryWrap,
      );
    } on HpkeException {
      // A wrap from before type and release were bound. The computer could
      // be lying about both, so the entry comes back phone-only: nothing of
      // it can then be released to a computer.
      try {
        dek = await hpkeOpen(
          _restoreKey!,
          recoveryInfo,
          legacyRecoveryAad(entryId),
          recoveryWrap,
        );
        policy = policy.copyWith(release: Release.phoneOnly);
      } on HpkeException {
        throw RpmError(
          ErrorCode.mismatch,
          'not wrapped to this recovery phrase, or tampered',
        );
      }
    }
    final prompt = Prompt(
      action: PromptAction.restore,
      // Shown so the user can check what the computer claims.
      label: policy.release == Release.phoneOnly
          ? '${label.trim()} (phone only)'
          : label.trim(),
      type: type,
      hostName: host.name,
    );
    try {
      return await _exclusive(() async {
        final rec = EntryRecord(
          id: Uint8List.fromList(entryId),
          label: label.trim(),
          type: type,
          policy: policy,
          created: now(),
          createdBy: host.pubHex,
        );
        await vault.createKey(rec.alias, policy.auth);
        try {
          final wrapped = await vault.seal(
            rec.alias,
            dek,
            BlobHeader.wrapAad(rec.id),
            prompt,
          );
          final done = EntryRecord(
            id: rec.id,
            label: rec.label,
            type: type,
            policy: policy,
            created: rec.created,
            createdBy: rec.createdBy,
            wrappedDek: Uint8List.fromList(wrapped),
          );
          state.entries[done.idHex] = done;
          await _persist();
          return okResponse(id, {'entry_id': done.idHex});
        } catch (_) {
          await vault.deleteKey(rec.alias);
          rethrow;
        }
      });
    } finally {
      wipe(dek);
    }
  }

  Future<RpmMessage> _totp(
    Object? id,
    Map<String, dynamic> j,
    Uint8List blob,
    TrustedHost host,
  ) async {
    final rec = _lookup(j);
    if (rec.type != SecretType.totp) {
      throw RpmError(ErrorCode.badRequest, 'entry is not a TOTP seed');
    }
    final h = _checkBlob(rec, blob);
    final prompt = Prompt(
      action: PromptAction.totp,
      label: rec.label,
      type: rec.type,
      hostName: host.name,
      hostNote: _note(j),
    );
    return _guarded(host, rec, () async {
      final pt = await _decrypt(rec, h, blob, prompt);
      try {
        final code = await totpAt(TotpParams.parseBytes(pt), now());
        return okResponse(id, {
          'code': code.code,
          'valid_for': code.validForSeconds,
        });
      } on FormatException {
        throw RpmError(ErrorCode.internal, 'stored TOTP secret unreadable');
      } finally {
        wipe(pt);
      }
    }, code: prompt);
  }

  Future<RpmMessage> _delete(
    Object? id,
    Map<String, dynamic> j,
    TrustedHost host,
  ) async {
    final rec = _lookup(j);
    final prompt = Prompt(
      action: PromptAction.delete,
      label: rec.label,
      type: rec.type,
      hostName: host.name,
      hostNote: _note(j),
    );
    return _guarded(host, null, () async {
      if (!await ui.confirm(prompt)) throw VaultDenied();
      await vault.deleteKey(rec.alias);
      state.entries.remove(rec.idHex);
      _lastPrompt.remove(rec.idHex);
      await _persist();
      return okResponse(id);
    }, code: prompt);
  }
}

bool _eqStr(String a, String b) => _eq(utf8.encode(a), utf8.encode(b));

bool _eq(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}
