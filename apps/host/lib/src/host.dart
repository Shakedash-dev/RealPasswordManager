import 'dart:async';
import 'dart:typed_data';

import 'package:rpm_core/io.dart';
import 'package:rpm_core/rpm_core.dart';

import 'store.dart';

/// Called with the 2-digit match code while the phone shows its prompt.
typedef MatchCode = void Function(String code);

/// Why a host operation could not run. [kind] lets a UI pick its wording;
/// [message] is already user-readable.
class HostException implements Exception {
  final HostError kind;
  final String message;
  HostException(this.kind, this.message);
  @override
  String toString() => message;
}

enum HostError {
  /// No phone paired, or an old direct-Wi-Fi pairing.
  notPaired,

  /// The phone did not answer (offline, app stopped, relay limit).
  unreachable,

  /// Bad input: duplicate label, wrong type for the action, empty secret.
  invalid,

  /// The phone is not in a restore session.
  notRestoring,

  /// Pairing: nobody scanned the code in time.
  pairingExpired,
}

/// Result of revealing an entry.
class Revealed {
  /// Plaintext, decrypted on this computer. Null when shown on the phone.
  /// The caller must wipe it when done.
  final Uint8List? plaintext;
  final String phoneName;
  bool get shownOnPhone => plaintext == null;
  Revealed(this.plaintext, this.phoneName);
}

class TotpResult {
  final String code;
  final int validFor;
  TotpResult(this.code, this.validFor);
}

class PhoneStatus {
  final String name;
  final int version;

  /// Recovery phrase fingerprint, or null if the phone has not set one up.
  final String? recovery;
  final bool restoring;
  PhoneStatus(this.name, this.version, this.recovery, this.restoring);
}

/// Per-entry outcome of [RpmHost.restore].
enum RestoreOutcome { restored, alreadyThere, notCovered, otherPhrase }

/// A pairing in progress: show [qr] (or [code]) to the phone, await [done].
class Pairing {
  final PairInvite invite;
  final String relayUrl;
  final Future<String> done; // the phone's name
  final Future<void> Function() cancel;
  Pairing._(this.invite, this.relayUrl, this.done, this.cancel);

  String get qr => invite.toQr();
  String get code => formatPairCode(invite.code);
}

/// Everything the computer side does, for the CLI and the desktop app.
/// The secret is encrypted and decrypted here; the phone wraps the keys.
class RpmHost {
  final HostStore store;

  /// Relay URL override (default: the one saved at pairing).
  final String? relay;

  /// Direct TCP address (development and tests only).
  final String? addr;

  /// How long to wait for the phone's handshake reply, per attempt.
  final Duration handshake;

  RpmHost(
    this.store, {
    this.relay,
    this.addr,
    this.handshake = const Duration(seconds: 15),
  });

  KeeperInfo? get phone => store.keeper;

  List<IndexEntry> get entries => store.index
    ..sort((a, b) => a.label.toLowerCase().compareTo(b.label.toLowerCase()));

  bool covered(IndexEntry e) => store.recoveryWrapOf(e) != null;

  /// Opens one session to the phone, runs [f], closes it.
  Future<T> withPhone<T>(
    Future<T> Function(RpmClient client, KeeperInfo phone) f,
  ) async {
    final k = store.keeper;
    if (k == null || (!k.viaRelay && k.address == null && addr == null)) {
      throw HostException(
        HostError.notPaired,
        'not paired. Run `realpm pair` and scan the QR with the phone.',
      );
    }
    if (!k.viaRelay && addr == null) {
      throw HostException(
        HostError.notPaired,
        'this pairing is from an older version (direct Wi-Fi). '
        'Run `realpm pair` again to switch to the relay.',
      );
    }
    final (hostKey, _) = await store.hostIdentity();
    final RpmClient c;
    NtfyRelay? r;
    if (addr != null) {
      final (h, p) = parseAddress(addr!);
      c = await RpmClient.connect(
        await connectTcp(h, p),
        hostKey: hostKey,
        keeperPub: k.pub,
        tokens: store.sessionTokens,
      );
    } else {
      r = NtfyRelay(relay ?? k.relay!);
      try {
        c = await _connectRelay(r, k, hostKey);
      } catch (_) {
        r.close();
        rethrow;
      }
    }
    try {
      return await f(c, k);
    } finally {
      await c.close();
      r?.close();
    }
  }

  /// One retry with a fresh session: the public relay keeps no copies, so a
  /// message sent while the phone was reconnecting is simply gone.
  Future<RpmClient> _connectRelay(
    NtfyRelay relay,
    KeeperInfo k,
    NoiseKeyPair hostKey,
  ) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await RpmClient.connect(
          await relayConnect(relay, outTopic: k.h2k!, inTopic: k.k2h!),
          hostKey: hostKey,
          keeperPub: k.pub,
          timeout: handshake,
          tokens: store.sessionTokens,
        );
      } on TimeoutException {
        if (attempt >= 1) {
          throw HostException(
            HostError.unreachable,
            'the phone did not answer. Is RPM Keeper running and online? '
            '(It needs internet access; any network works. If its status '
            'line says the relay refused a reply, the relay hit a limit.)',
          );
        }
      } on FramingException {
        if (attempt >= 1) rethrow;
      }
    }
  }

  Future<PhoneStatus> ping() => withPhone((c, k) async {
    final r = await c.request(Op.ping, {});
    return PhoneStatus(
      '${r.json['name']}',
      (r.json['version'] as num).toInt(),
      r.json['recovery'] as String?,
      r.json['restoring'] == true,
    );
  });

  /// Starts pairing. The QR (or typed code) proves the user is here, so
  /// pairing asks for no per-request code.
  Future<Pairing> pair({String? name, String? relayUrl}) async {
    final (hostKey, savedName) = await store.hostIdentity(defaultName: name);
    var hostName = savedName;
    if (name != null && name != savedName) {
      hostName = name;
      await store.setHostName(name);
    }
    final url = relayUrl ?? relay ?? defaultRelay;
    final r = NtfyRelay(url);
    final invite = PairInvite.generate(relay: url);
    final waiter = await InviteWaiter.open(r, invite);
    var cancelled = false;
    Future<void> close() async {
      cancelled = true;
      await waiter.close();
      r.close();
    }

    Future<String> run() async {
      try {
        final h2k = randomRelayTopic(), k2h = randomRelayTopic();
        final keys = StreamIterator(waiter.keeperKeys);
        final deadline = DateTime.now().add(pairingTtl);
        while (true) {
          final left = deadline.difference(DateTime.now());
          if (cancelled ||
              left.isNegative ||
              !await keys.moveNext().timeout(left, onTimeout: () => false)) {
            throw HostException(
              HostError.pairingExpired,
              'no phone scanned the code within 2 minutes.',
            );
          }
          final pub = keys.current;
          try {
            final (client, resp) = await RpmClient.pair(
              await relayConnect(
                r,
                outTopic: waiter.outTopic,
                inTopic: waiter.inTopic,
              ),
              hostKey: hostKey,
              keeperPub: pub,
              psk: await invite.psk(),
              hostName: hostName,
              helloExtra: {
                'relay': {'h2k': h2k, 'k2h': k2h},
              },
              tokens: store.sessionTokens,
            );
            await client.close();
            final phoneName = '${resp.json['name'] ?? 'phone'}';
            store.keeper = KeeperInfo(
              phoneName,
              pub,
              relay: url,
              h2k: h2k,
              k2h: k2h,
            );
            return phoneName;
          } on RpmError {
            rethrow; // declined on the phone
          } catch (_) {
            // Not our phone (wrong key or a stray message): keep waiting.
          }
        }
      } finally {
        if (!cancelled) await close();
      }
    }

    return Pairing._(invite, url, run(), close);
  }

  /// Encrypts [secret] here and stores it; the phone wraps its key. Wipes
  /// [secret].
  Future<IndexEntry> add({
    required String label,
    required SecretType type,
    required Uint8List secret,
    String? url,
    List<String> tags = const [],
    bool phoneOnly = false,
    String? reason,
    MatchCode? onMatchCode,
  }) async {
    label = label.trim();
    try {
      if (label.isEmpty) {
        throw HostException(HostError.invalid, 'a label is required');
      }
      if (store.index.any(
        (e) => e.label.toLowerCase() == label.toLowerCase(),
      )) {
        throw HostException(
          HostError.invalid,
          'an entry named "$label" already exists',
        );
      }
      if (secret.isEmpty) {
        throw HostException(HostError.invalid, 'empty secret');
      }
      return await withPhone((client, k) async {
        final r = await client.createEntry(
          {
            'type': typeToWire(type),
            'label': label,
            if (phoneOnly) 'release': 'phone_only',
            'reason': ?reason,
          },
          body: secret,
          onMatchCode: onMatchCode,
        );
        final e = IndexEntry(
          id: r.json['entry_id'] as String,
          label: label,
          type: type,
          url: url,
          tags: tags,
          created: DateTime.now(),
          release: releaseFromWire(r.json['release']),
        );
        store.addEntry(e, r.body);
        return e;
      });
    } finally {
      secret.fillRange(0, secret.length, 0);
    }
  }

  /// Decrypts [e] here (default), or shows it on the phone ([onPhone], and
  /// always for TOTP seeds and phone-only entries).
  Future<Revealed> reveal(
    IndexEntry e, {
    bool onPhone = false,
    String? reason,
    MatchCode? onMatchCode,
  }) {
    final phone =
        onPhone || e.type == SecretType.totp || e.release == Release.phoneOnly;
    final blob = store.readBlob(e.id);
    return withPhone((client, k) async {
      final r = await client.revealEntry(
        {'entry_id': e.id, 'mode': phone ? 'phone' : 'host', 'reason': ?reason},
        body: blob,
        onMatchCode: onMatchCode,
      );
      if (phone || r.json['shown_on_phone'] == true) {
        return Revealed(null, k.name);
      }
      return Revealed(r.body, k.name);
    });
  }

  /// Current code; the seed never leaves the phone.
  Future<TotpResult> totp(
    IndexEntry e, {
    String? reason,
    MatchCode? onMatchCode,
  }) {
    if (e.type != SecretType.totp) {
      throw HostException(
        HostError.invalid,
        '"${e.label}" is not a TOTP entry',
      );
    }
    final blob = store.readBlob(e.id);
    return withPhone((client, k) async {
      final r = await client.request(
        Op.totp,
        {'entry_id': e.id, 'reason': ?reason},
        body: blob,
        onMatchCode: onMatchCode,
      );
      return TotpResult(
        r.json['code'] as String,
        (r.json['valid_for'] as num).toInt(),
      );
    });
  }

  /// Deletes the key on the phone (confirmed there), then the local copy.
  /// [localIfUnknown]: also drop it locally when the phone has no record.
  /// Returns false when only the local copy was removed.
  Future<bool> delete(
    IndexEntry e, {
    bool localIfUnknown = false,
    MatchCode? onMatchCode,
  }) => withPhone((client, k) async {
    var onPhone = true;
    try {
      await client.request(Op.delete, {
        'entry_id': e.id,
      }, onMatchCode: onMatchCode);
    } on RpmError catch (err) {
      if (err.code != ErrorCode.unknownEntry || !localIfUnknown) rethrow;
      onPhone = false;
    }
    store.removeEntry(e.id);
    return onPhone;
  });

  /// Covers entries made before the recovery phrase (one approval each).
  /// [onWait] is told when the phone asks to slow down.
  Future<List<IndexEntry>> addRecovery({
    void Function(IndexEntry e)? onCovered,
    void Function(int seconds)? onWait,
    void Function(IndexEntry e, String code)? onMatchCode,
    void Function(int count, String phone)? onStart,
  }) async {
    final todo = store.index.where((e) => !covered(e)).toList();
    if (todo.isEmpty) return const [];
    return withPhone((client, k) async {
      onStart?.call(todo.length, k.name);
      for (final e in todo) {
        final blob = store.readBlob(e.id);
        final (_, n) = parseBlobHeader(blob);
        final r = await _patient(
          () => client.request(
            Op.addRecovery,
            {'entry_id': e.id},
            body: Uint8List.sublistView(blob, 0, n),
            onMatchCode: (c) => onMatchCode?.call(e, c),
          ),
          onWait,
        );
        store.updateEntry(e.withRecoveryWrap(r.body));
        onCovered?.call(e);
      }
      return todo;
    });
  }

  /// New phone restored from the phrase: re-keys every covered entry onto
  /// it (one approval each). Stops at the first other error (a denial):
  /// running it again carries on.
  Future<Map<IndexEntry, RestoreOutcome>> restore({
    void Function(IndexEntry e, RestoreOutcome o)? onEntry,
    void Function(IndexEntry e, String code)? onMatchCode,
    void Function(int count, String phone)? onStart,
  }) async {
    final all = store.index;
    if (all.isEmpty) {
      throw HostException(
        HostError.invalid,
        'no entries here; on a new computer `realpm restore-backup` first',
      );
    }
    return withPhone((client, k) async {
      final ping = await client.request(Op.ping, {});
      if (ping.json['restoring'] != true) {
        throw HostException(
          HostError.notRestoring,
          '${k.name} is not restoring. On the new phone choose "Restore with '
          'recovery phrase" and type the 24 words, then run this again.',
        );
      }
      onStart?.call(all.length, k.name);
      final out = <IndexEntry, RestoreOutcome>{};
      void note(IndexEntry e, RestoreOutcome o) {
        out[e] = o;
        onEntry?.call(e, o);
      }

      for (final e in all) {
        final wrap = store.recoveryWrapOf(e);
        if (wrap == null) {
          note(e, RestoreOutcome.notCovered);
          continue;
        }
        try {
          await client.request(
            Op.restore,
            {
              'entry_id': e.id,
              'label': e.label,
              'type': typeToWire(e.type),
              if (e.release == Release.phoneOnly) 'release': 'phone_only',
            },
            body: wrap,
            onMatchCode: (c) => onMatchCode?.call(e, c),
          );
          note(e, RestoreOutcome.restored);
        } on RpmError catch (err) {
          if (err.message == 'exists') {
            note(e, RestoreOutcome.alreadyThere);
          } else if (err.code == ErrorCode.mismatch) {
            note(e, RestoreOutcome.otherPhrase);
          } else {
            rethrow;
          }
        }
      }
      return out;
    });
  }
}

/// Runs [f]; when the phone says to slow down, waits and tries again.
Future<T> _patient<T>(
  Future<T> Function() f,
  void Function(int seconds)? onWait,
) async {
  for (var i = 0; ; i++) {
    try {
      return await f();
    } on RpmError catch (e) {
      if (e.code != ErrorCode.rateLimited || i >= 5) rethrow;
      final s =
          int.tryParse(
            RegExp(r'(\d+)s').firstMatch(e.message)?.group(1) ?? '',
          ) ??
          60;
      onWait?.call(s);
      await Future<void>.delayed(Duration(seconds: s));
    }
  }
}

/// User-readable text for a phone error.
String explainRpmError(RpmError e) => switch (e.code) {
  ErrorCode.denied => 'denied on the phone',
  ErrorCode.rateLimited => 'rate limited by the phone: ${e.message}',
  ErrorCode.unknownEntry => 'the phone does not know this entry (deleted there?). `realpm rm --local` drops the local copy',
  ErrorCode.mismatch =>
    'the stored blob does not match this entry (tampered or corrupt)',
  ErrorCode.policy => e.message,
  ErrorCode.cloned =>
    '${e.message}. Someone may have copied this computer\'s RPM folder; '
        'if you did not, treat this computer as compromised',
  _ => '${e.code}: ${e.message}',
};
