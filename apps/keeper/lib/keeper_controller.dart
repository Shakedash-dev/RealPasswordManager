import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:rpm_core/io.dart';
import 'package:rpm_core/rpm_core.dart';

import 'platform/platform.dart';

Relay _ntfy(String url) => NtfyRelay(url);

/// Owns the [Keeper], its relay listener and persistence. One per process.
class KeeperController extends ChangeNotifier {
  final KeeperPlatform platform;
  final KeyVault vault;
  final KeeperUi ui;

  /// Builds the relay client for a URL (tests inject an in-memory relay).
  final Relay Function(String url) relayFactory;

  /// iPhone: the app only listens while it is open. The computer is told
  /// (it waits and asks the user to open the app), and the listener picks
  /// up what the relay cached while the app was closed.
  final bool wakesOnOpen;

  KeeperController({
    required this.platform,
    required this.vault,
    required this.ui,
    this.relayFactory = _ntfy,
    this.wakesOnOpen = false,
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
  File get _seenFile => File('$_dir/relay_seen.json');

  /// What answering with the screen off needs (Android): no battery
  /// optimization (Doze cuts the network and kills the service otherwise)
  /// and, on Android 14+, permission to wake the screen.
  bool batteryExempt = true;
  bool fullScreenAllowed = true;
  bool get screenOffReady => batteryExempt && fullScreenAllowed;
  AppLifecycleListener? _life;

  /// Re-reads both settings (after returning from the Settings app).
  Future<void> checkBackground() async {
    try {
      batteryExempt = await platform.isIgnoringBatteryOptimizations();
      fullScreenAllowed = await platform.canUseFullScreenIntent();
    } catch (_) {
      return;
    }
    notifyListeners();
  }

  Future<void> fixBattery() => platform.requestIgnoreBatteryOptimizations();
  Future<void> fixFullScreen() => platform.requestFullScreenIntent();

  /// Opens Android's settings for the "running in the background" channel
  /// only (Android insists on that notification; the user may turn it off
  /// there). Requests use another channel and keep working.
  Future<void> hideStatusNotification() =>
      platform.openStatusNotificationSettings();

  /// Re-checks the screen-off settings whenever the app comes back to the
  /// front (the user may have just changed them). Needs the Flutter binding.
  void watchLifecycle() => _life ??= AppLifecycleListener(
    onResume: () {
      checkBackground();
      // iPhone: the stream was frozen while the app was away; reconnect now
      // and pick up what the computer sent meanwhile.
      if (wakesOnOpen) _listener?.wake();
    },
  );

  Future<void> init() async {
    unawaited(checkBackground());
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
        onInternalError: (e, st) => debugPrint('RPM internal error: $e\n$st'),
        wakesOnOpen: wakesOnOpen,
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
    // Shown in the always-on notification too, so it is seen even if the
    // app is never opened.
    if (e.action == 'clone') {
      platform
          .startForegroundService(
            'Blocked ${e.host}: its key was copied. Open RPM.',
          )
          .catchError((_) {});
    }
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

  /// No recovery phrase yet: the app shows setup and nothing else. Entries
  /// cannot be created until it is done (the keeper refuses `wrap`).
  bool get needsSetup => _keeper != null && _keeper!.state.recoveryPub == null;

  /// A new phrase, made ON THE PHONE. Nothing is stored until
  /// [confirmPhrase], after the user has written the words down.
  RecoveryPhrase newPhrase() => RecoveryPhrase.generate();

  /// Keeps only the phrase's public key, then wipes the phrase.
  Future<void> confirmPhrase(RecoveryPhrase p) async {
    try {
      final k = await p.keyPair();
      await keeper.setRecoveryKey(k.pk);
      k.sk.fillRange(0, k.sk.length, 0);
      recoveryFingerprintText = await recoveryFingerprint(k.pk);
    } finally {
      p.wipe();
    }
    notifyListeners();
  }

  /// New phone: the user typed the phrase. Opens a restore session (key in
  /// memory only, 30 minutes) for `realpm restore` on the computer. Throws
  /// [PhraseException] for typos, [StateError] if this phone already has a
  /// different phrase.
  Future<void> restoreFromPhrase(String words) async {
    final p = await RecoveryPhrase.parse(words);
    try {
      final k = await p.keyPair();
      await keeper.beginRestore(k);
      k.sk.fillRange(0, k.sk.length, 0);
      recoveryFingerprintText = await recoveryFingerprint(k.pk);
    } finally {
      p.wipe();
    }
    notifyListeners();
  }

  bool get restoring => _keeper?.restoring ?? false;

  void finishRestore() {
    keeper.endRestore();
    notifyListeners();
  }

  Future<void> clearLockouts() async {
    await keeper.clearLockouts();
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
      catchUp: wakesOnOpen
          ? RelayCatchUp(seen: _loadSeen(), onChanged: _saveSeen)
          : null,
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

  Map<String, int> _loadSeen() {
    try {
      if (!_seenFile.existsSync()) return {};
      return (jsonDecode(_seenFile.readAsStringSync()) as Map).map(
        (k, v) => MapEntry(k as String, (v as num).toInt()),
      );
    } catch (_) {
      return {};
    }
  }

  void _saveSeen(Map<String, int> seen) {
    try {
      _atomicWrite(_seenFile, utf8.encode(jsonEncode(seen)));
    } catch (_) {}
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
