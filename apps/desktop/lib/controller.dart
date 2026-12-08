import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:rpm_core/io.dart';
import 'package:rpm_core/rpm_core.dart';
import 'package:rpm_host/rpm_host.dart';

/// What the window shows while it waits for the phone.
class Pending {
  final String title;

  /// The random code the phone made, once the request reaches it.
  final String? code;

  /// True: the user types [code] on the phone (add, delete). False: the
  /// phone shows it too and the user compares (viewing).
  final bool typed;

  /// Progress text for multi-entry operations ("3 of 12").
  final String? progress;
  const Pending(this.title, {this.code, this.progress, this.typed = false});
}

/// The desktop app's state. All crypto and phone traffic goes through
/// [RpmHost], the same code the `realpm` CLI runs, on the same store.
class DesktopController extends ChangeNotifier {
  final RpmHost host;
  DesktopController(this.host);

  /// Keeps the relay connection open between operations (the startup ping
  /// opens it), so each request skips the subscribe and TLS setup.
  factory DesktopController.fromEnvironment() => DesktopController(
    RpmHost(HostStore.fromEnv(Platform.environment), persistent: true),
  );

  List<IndexEntry> _entries = [];
  List<IndexEntry> get entries => _entries;
  KeeperInfo? get phone => host.phone;
  bool get paired => phone?.viaRelay ?? false;

  PhoneStatus? status;

  /// Null until the first ping finishes.
  bool? reachable;

  Pending? pending;
  bool get busy => pending != null;

  /// Last failure, already user-readable. The UI shows it and clears it.
  String? error;

  /// Store last changed after the last backup (or never backed up).
  bool get backupStale => host.store.backupStale && _entries.isNotEmpty;

  int get uncovered => _entries.where((e) => !host.covered(e)).length;
  bool covered(IndexEntry e) => host.covered(e);

  void refresh() {
    _entries = host.entries;
    notifyListeners();
  }

  void clearError() {
    error = null;
    notifyListeners();
  }

  void _set(Pending? p) {
    pending = p;
    notifyListeners();
  }

  /// Runs [op] with a waiting state; returns null and sets [error] on
  /// failure. One operation at a time.
  Future<T?> _run<T>(
    String title,
    Future<T> Function(void Function(String code) onCode) op, {
    bool typed = false,
  }) async {
    if (busy) return null;
    error = null;
    _set(Pending(title, typed: typed));
    try {
      final r = await op((code) {
        if (pending != null) {
          _set(
            Pending(
              pending!.title,
              code: code,
              progress: pending!.progress,
              typed: pending!.typed,
            ),
          );
        }
      });
      return r;
    } catch (e) {
      error = describe(e);
      if (e is HostException && e.kind == HostError.unreachable) {
        reachable = false;
      }
      return null;
    } finally {
      pending = null;
      refresh();
    }
  }

  Future<void> ping() async {
    final s = await _run(
      'Checking ${phone?.name ?? 'the phone'}',
      (_) => host.ping(),
    );
    status = s;
    reachable = s != null;
    notifyListeners();
  }

  /// Starts pairing; the UI shows [Pairing.qr] and awaits [finishPairing].
  Future<Pairing?> startPairing(String computerName) async {
    try {
      error = null;
      return await host.pair(
        name: computerName.trim().isEmpty ? null : computerName.trim(),
      );
    } catch (e) {
      error = describe(e);
      notifyListeners();
      return null;
    }
  }

  Future<String?> finishPairing(Pairing p) async {
    try {
      final name = await p.done;
      reachable = true;
      status = null;
      return name;
    } catch (e) {
      error = describe(e);
      return null;
    } finally {
      pending = null;
      refresh();
    }
  }

  Future<String> computerName() async => (await host.store.hostIdentity()).$2;

  Future<IndexEntry?> add({
    required String label,
    required SecretType type,
    required Uint8List secret,
    String? url,
    List<String> tags = const [],
    bool phoneOnly = false,
  }) => _run(
    'Approve saving "$label" on ${phone?.name}',
    (code) => host.add(
      label: label,
      type: type,
      secret: secret,
      url: url,
      tags: tags,
      phoneOnly: phoneOnly,
      onMatchCode: code,
    ),
    typed: true,
  );

  /// Plaintext decrypted here, or null (shown on the phone, or failed:
  /// check [error]). The caller wipes it.
  Future<Revealed?> reveal(IndexEntry e, {bool onPhone = false}) => _run(
    'Approve "${e.label}" on ${phone?.name}',
    (code) => host.reveal(e, onPhone: onPhone, onMatchCode: code),
  );

  Future<TotpResult?> totp(IndexEntry e) => _run(
    'Approve a code for "${e.label}" on ${phone?.name}',
    (code) => host.totp(e, onMatchCode: code),
  );

  Future<bool> delete(IndexEntry e) async =>
      await _run(
        'Confirm deleting "${e.label}" on ${phone?.name}',
        (code) => host.delete(e, localIfUnknown: true, onMatchCode: code),
        typed: true,
      ) !=
      null;

  /// Writes a backup; returns the entry count, or null on failure.
  int? backup(String path) {
    try {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
      final n = host.store.writeBackup(f);
      refresh();
      return n;
    } catch (e) {
      error = describe(e);
      notifyListeners();
      return null;
    }
  }

  int? restoreBackup(String path) {
    try {
      final n = host.store.restoreBackup(File(path));
      refresh();
      return n;
    } catch (e) {
      error = describe(e);
      notifyListeners();
      return null;
    }
  }

  Future<int?> addRecovery() async {
    var done = 0, total = 0;
    final r = await _run(
      'Add older secrets to the recovery phrase',
      (code) => host.addRecovery(
        onStart: (n, _) => total = n,
        onMatchCode: (e, c) => _set(
          Pending(
            'Approve "${e.label}" on ${phone?.name}',
            code: c,
            progress: '${done + 1} of $total',
          ),
        ),
        onCovered: (_) => done++,
        onWait: (s) => _set(
          Pending(
            'The phone asked to slow down',
            progress: 'Waiting ${s}s, ${done + 1} of $total',
          ),
        ),
      ),
    );
    return r?.length;
  }

  /// Restore onto a phone that typed the recovery phrase.
  Future<Map<IndexEntry, RestoreOutcome>?> restore() async {
    var done = 0, total = 0;
    return _run(
      'Move secrets onto ${phone?.name}',
      (code) => host.restore(
        onStart: (n, _) => total = n,
        onEntry: (_, _) => done++,
        onMatchCode: (e, c) => _set(
          Pending(
            'Approve "${e.label}" on ${phone?.name}',
            code: c,
            progress: '${done + 1} of $total',
          ),
        ),
      ),
    );
  }
}

/// User-readable text for anything an operation can throw.
String describe(Object e) => switch (e) {
  HostException() => _cap(e.message),
  RpmError() => _cap(explainRpmError(e)),
  StoreException() => _cap(e.message),
  SocketException() =>
    'No connection (${e.message}). Check this computer\'s internet connection.',
  RelayException() => 'Relay: ${e.message}',
  FramingException() => 'The phone closed the connection. If you removed this computer on the phone, pair again.',
  TimeoutException() => 'Timed out waiting for the phone.',
  NoiseException() => 'Secure handshake failed (wrong phone key?).',
  FileSystemException() => '${e.message}: ${e.path}',
  _ => '$e',
};

String _cap(String s) => s.isEmpty ? s : s[0].toUpperCase() + s.substring(1);
