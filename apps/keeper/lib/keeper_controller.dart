import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:rps_core/io.dart';
import 'package:rps_core/rps_core.dart';

import 'platform/platform.dart';

Relay _ntfy(String url) => NtfyRelay(url);

/// Owns the [Keeper], its relay listener and persistence. One per process.
class KeeperController extends ChangeNotifier {
  final KeeperPlatform platform;
  final KeyVault vault;
  final KeeperUi ui;

  /// Builds the relay client for a URL (tests inject an in-memory relay).
  final Relay Function(String url) relayFactory;

  KeeperController({
    required this.platform,
    required this.vault,
    required this.ui,
    this.relayFactory = _ntfy,
  });

  Keeper? _keeper;
  AuditLog audit = AuditLog();
  bool auditIntact = true;
  String? recoveryFingerprintText;
  Future<void> _auditWrite = Future.value();
  RelayKeeperListener? _listener;
  Relay? _relay;
  String? _dir;
  String relayUrl = defaultRelay;
  Object? error;
  bool get running => _listener != null;

  /// True once the relay subscription is up (requests can arrive).
  bool get online => _listener?.online ?? false;

  /// Why the relay refused the phone's last reply, if it did ("daily quota
  /// reached"), for the status line. Null when the last reply went out.
  String? get relayError {
    final e = _listener?.lastError;
    if (e == null) return null;
    return e is RelayException ? e.message : '$e';
  }

  Keeper get keeper => _keeper!;
  bool get ready => _keeper != null;

  List<EntryRecord> get entries {
    final l = _keeper?.state.entries.values.toList() ?? [];
    l.sort((a, b) => a.label.toLowerCase().compareTo(b.label.toLowerCase()));
    return l;
  }

  List<TrustedHost> get hosts => _keeper?.state.hosts.values.toList() ?? [];

  File get _stateFile => File('$_dir/state.json');
  File get _keyFile => File('$_dir/keeper_key.bin');
  File get _auditFile => File('$_dir/audit.jsonl');
  File get _relayFile => File('$_dir/relay.txt');

  Future<void> init() async {
    try {
      _dir = await platform.filesDir();
      final staticKey = await _loadOrCreateKey();
      if (_relayFile.existsSync()) {
        final r = _relayFile.readAsStringSync().trim();
        if (r.isNotEmpty) relayUrl = r;
      }
      final state = _loadState();
      if (_auditFile.existsSync()) {
        audit = AuditLog.fromJsonl(_auditFile.readAsStringSync());
        auditIntact = await AuditLog.verify(audit.records);
      }
      recoveryFingerprintText = state.recoveryPub == null
          ? null
          : await recoveryFingerprint(state.recoveryPub!);
      _keeper = Keeper(
        name: await platform.deviceName(),
        staticKey: staticKey,
        vault: vault,
        ui: ui,
        state: state,
        onStateChanged: _save,
        onAudit: _onAudit,
        onInternalError: (e, st) => debugPrint('RPS internal error: $e\n$st'),
      );
      await start();
    } catch (e) {
      error = e;
      notifyListeners();
      rethrow;
    }
  }

  Future<NoiseKeyPair> _loadOrCreateKey() async {
    if (_keyFile.existsSync()) {
      final priv = await platform.unwrapDeviceSecret(
        _keyFile.readAsBytesSync(),
      );
      return NoiseKeyPair.fromPrivate(priv);
    }
    final kp = await NoiseKeyPair.generate();
    _atomicWrite(_keyFile, await platform.wrapDeviceSecret(kp.priv));
    return kp;
  }

  KeeperState _loadState() {
    if (!_stateFile.existsSync()) return KeeperState();
    return KeeperState.fromJson(
      jsonDecode(_stateFile.readAsStringSync()) as Map<String, dynamic>,
    );
  }

  void _atomicWrite(File f, List<int> bytes) {
    final tmp = File('${f.path}.tmp');
    tmp.writeAsBytesSync(bytes, flush: true);
    tmp.renameSync(f.path);
  }

  Future<void> _save(KeeperState s) async {
    _atomicWrite(_stateFile, utf8.encode(jsonEncode(s.toJson())));
    notifyListeners();
  }

  void _onAudit(AuditEvent e) {
    _auditWrite = _auditWrite
        .then((_) async {
          await audit.append(e);
          _atomicWrite(_auditFile, utf8.encode(audit.toJsonl()));
          notifyListeners();
        })
        .catchError((_) {});
  }

  /// Waits for pending audit writes (tests).
  Future<void> flushAudit() => _auditWrite;

  /// Generates a recovery key pair ON THE PHONE. Nothing is stored until
  /// [enableRecovery] is called with the public key, after the user has
  /// written the private key down.
  Future<(HpkeKeyPair, String)> newRecoveryKey() async {
    final k = await HpkeKeyPair.generate();
    return (k, await encodeRecoveryKey(k.sk));
  }

  Future<void> enableRecovery(Uint8List pub) async {
    await keeper.setRecoveryKey(pub);
    recoveryFingerprintText = await recoveryFingerprint(pub);
    notifyListeners();
  }

  Future<void> disableRecovery() async {
    await keeper.setRecoveryKey(null);
    recoveryFingerprintText = null;
    notifyListeners();
  }

  void clearLockouts() {
    keeper.clearLockouts();
    notifyListeners();
  }

  Future<void> start() async {
    if (_listener != null) return;
    final relay = relayFactory(relayUrl);
    _relay = relay;
    final l = RelayKeeperListener(
      relay,
      keeper,
      onStatus: (_) => notifyListeners(),
    );
    _listener = l;
    error = null;
    await platform.startForegroundService(
      'Ready for requests from your computers',
    );
    notifyListeners();
    await l.start();
    notifyListeners();
  }

  Future<void> stop() async {
    final l = _listener;
    _listener = null;
    await l?.stop();
    final r = _relay;
    _relay = null;
    if (r is NtfyRelay) r.close();
    await platform.stopForegroundService();
    notifyListeners();
  }

  /// The user scanned the computer's QR or typed its code. Throws
  /// [FormatException] for a malformed code.
  Future<void> pairWithCode(String text) async {
    final invite = PairInvite.parse(text, relay: relayUrl);
    if (invite.relay != relayUrl) {
      // A computer on a self-hosted relay: this phone follows it.
      relayUrl = invite.relay;
      _relayFile.writeAsStringSync(relayUrl);
      if (running) {
        await stop();
        await start();
      }
    }
    if (!running) await start();
    await _listener!.openInvite(invite);
    notifyListeners();
  }

  void cancelPairing() {
    keeper.cancelPairing();
    _listener?.refresh();
    notifyListeners();
  }

  Future<void> removeHost(TrustedHost h) => keeper.removeHost(h.pub);

  Future<void> setPolicy(EntryRecord e, Policy p) async {
    e.policy = p;
    await _save(keeper.state);
  }

  /// Delete initiated on the phone: confirm, then drop key + registry. The
  /// host's blob becomes undecryptable garbage.
  Future<bool> deleteEntry(EntryRecord e) async {
    final p = Prompt(
      action: PromptAction.delete,
      label: e.label,
      type: e.type,
      hostName: 'this phone',
    );
    if (!await platform.authenticate(p)) return false;
    await vault.deleteKey(e.alias);
    keeper.state.entries.remove(e.idHex);
    await _save(keeper.state);
    return true;
  }

  @visibleForTesting
  Uint8List get staticPub => keeper.staticKey.pub;
}
