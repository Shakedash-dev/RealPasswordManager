import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:rps_core/io.dart';
import 'package:rps_core/rps_core.dart';

import 'platform/platform.dart';

const defaultPort = 7787;

/// Owns the [Keeper], its TCP listener and persistence. One per process.
class KeeperController extends ChangeNotifier {
  final KeeperPlatform platform;
  final KeyVault vault;
  final KeeperUi ui;
  final int port;
  final Object bindAddress;

  KeeperController({
    required this.platform,
    required this.vault,
    required this.ui,
    this.port = defaultPort,
    this.bindAddress = '0.0.0.0',
  });

  Keeper? _keeper;
  AuditLog audit = AuditLog();
  bool auditIntact = true;
  String? recoveryFingerprintText;
  Future<void> _auditWrite = Future.value();
  KeeperServer? _server;
  String? _dir;
  String? lanAddress;
  Object? error;
  bool get running => _server != null;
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

  Future<void> init() async {
    try {
      _dir = await platform.filesDir();
      final staticKey = await _loadOrCreateKey();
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
    if (_server != null) return;
    _server = await KeeperServer.bind(keeper, address: bindAddress, port: port);
    lanAddress = await _findLanAddress();
    error = null;
    await platform.startForegroundService(
      'Listening on ${lanAddress ?? 'no network'}:${_server!.port}',
    );
    notifyListeners();
  }

  Future<void> stop() async {
    await _server?.close();
    _server = null;
    await platform.stopForegroundService();
    notifyListeners();
  }

  int get boundPort => _server?.port ?? port;

  /// Best guess at the address a computer on the same LAN should dial.
  Future<String?> _findLanAddress() async {
    try {
      final ifs = await NetworkInterface.list(type: InternetAddressType.IPv4);
      return pickLanAddress([
        for (final i in ifs)
          for (final a in i.addresses)
            if (!a.isLoopback && !a.isLinkLocal) (i.name, a.address),
      ]);
    } catch (_) {
      return null;
    }
  }

  Future<PairingOffer> startPairing() async {
    lanAddress = await _findLanAddress() ?? lanAddress;
    final o = keeper.startPairing(
      address: '${lanAddress ?? '127.0.0.1'}:$boundPort',
    );
    notifyListeners();
    return o;
  }

  void cancelPairing() {
    keeper.cancelPairing();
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

/// Picks the address a computer on the same network can reach. Wi-Fi first,
/// then the phone's own hotspot (Samsung swlan0, ap0, ...), then USB/Ethernet
/// tethering. Mobile data (rmnet, ccmni, ...) and VPN tunnels are never
/// offered: a computer cannot reach them, and the QR would point nowhere.
String? pickLanAddress(List<(String name, String address)> candidates) {
  int? rank(String n) {
    if (RegExp(r'^wlan\d').hasMatch(n)) return 0;
    if (RegExp(r'^(swlan|ap|softap|wlan)').hasMatch(n)) return 1;
    if (RegExp(r'^(eth|rndis|usb|ncm)').hasMatch(n)) return 2;
    return null;
  }

  final ok = [
    for (final c in candidates)
      if (rank(c.$1) != null) c,
  ]..sort((a, b) => rank(a.$1)!.compareTo(rank(b.$1)!));
  return ok.isEmpty ? null : ok.first.$2;
}
