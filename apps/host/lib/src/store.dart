import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:rpm_core/rpm_core.dart';

import 'os_keyring.dart';

export 'os_keyring.dart' show MacKeychainStash, DpapiStash;

class StoreException implements Exception {
  final String message;
  StoreException(this.message);
  @override
  String toString() => message;
}

/// Metadata the host keeps in plaintext. Never contains secret material.
class IndexEntry {
  final String id;
  final String label;
  final SecretType type;
  final List<String> tags;
  final String? url;
  final DateTime created;
  final Release release;

  /// HPKE(recovery_pub, DEK) for an entry made before the phone had a
  /// recovery phrase (`realpm add-recovery`). Newer blobs carry it in their
  /// header instead.
  final Uint8List? recoveryWrap;

  IndexEntry({
    required this.id,
    required this.label,
    required this.type,
    this.tags = const [],
    this.url,
    required this.created,
    this.release = Release.host,
    this.recoveryWrap,
  });

  IndexEntry withRecoveryWrap(Uint8List w) => IndexEntry(
    id: id,
    label: label,
    type: type,
    tags: tags,
    url: url,
    created: created,
    release: release,
    recoveryWrap: w,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'label': label,
    'type': typeToWire(type),
    'tags': tags,
    'url': ?url,
    'created': created.toUtc().toIso8601String(),
    'release': releaseToWire(release),
    if (recoveryWrap != null) 'recovery_wrap': base64Encode(recoveryWrap!),
  };

  static IndexEntry fromJson(Map<String, dynamic> j) => IndexEntry(
    id: j['id'] as String,
    label: j['label'] as String,
    type: typeFromWire(j['type']),
    tags: (j['tags'] as List? ?? const []).cast<String>(),
    url: j['url'] as String?,
    created: DateTime.parse(j['created'] as String),
    release: j['release'] == null
        ? Release.host
        : releaseFromWire(j['release']),
    recoveryWrap: j['recovery_wrap'] == null
        ? null
        : base64Decode(j['recovery_wrap'] as String),
  );
}

class KeeperInfo {
  final String name;
  final Uint8List pub;

  /// Relay URL and this host's topics (host->keeper, keeper->host).
  final String? relay;
  final String? h2k;
  final String? k2h;

  /// Legacy direct-TCP address (paired before the relay transport).
  final String? address;

  /// The phone only listens while its app is open (iPhone): requests are
  /// cached on the relay and the computer waits for the user to open it.
  final bool wakeOnOpen;

  KeeperInfo(
    this.name,
    this.pub, {
    this.relay,
    this.h2k,
    this.k2h,
    this.address,
    this.wakeOnOpen = false,
  });

  KeeperInfo withWakeOnOpen(bool w) => KeeperInfo(
    name,
    pub,
    relay: relay,
    h2k: h2k,
    k2h: k2h,
    address: address,
    wakeOnOpen: w,
  );

  bool get viaRelay => relay != null && h2k != null && k2h != null;

  Map<String, dynamic> toJson() => {
    'name': name,
    'pub': hexEncode(pub),
    if (relay != null) 'relay': relay,
    if (h2k != null) 'h2k': h2k,
    if (k2h != null) 'k2h': k2h,
    if (address != null) 'addr': address,
    if (wakeOnOpen) 'wake': 'open',
  };
  static KeeperInfo fromJson(Map<String, dynamic> j) => KeeperInfo(
    j['name'] as String,
    hexDecode(j['pub'] as String),
    relay: j['relay'] as String?,
    h2k: j['h2k'] as String?,
    k2h: j['k2h'] as String?,
    address: j['addr'] as String?,
    wakeOnOpen: j['wake'] == 'open',
  );
}

/// `$RPM_HOME` (default `~/.local/share/rpm`):
///   host.json    name + host Noise static key, or where the keyring holds it (0600)
///   session.json last session token from the phone (clone detection)
///   keeper.json  paired keeper pub + relay topics (0600)
///   index.json   labels/types/urls, no secrets   (0600)
///   `blobs/<id>.rpmblob`                          (0600)
class HostStore {
  final Directory dir;

  /// Where the host private key lives when the OS offers a keyring; null =
  /// in host.json.
  final KeyStash? stash;
  HostStore(this.dir, {this.stash});

  /// RPM_KEYRING=0 keeps the key in host.json even if a keyring exists.
  static HostStore fromEnv(Map<String, String> env) {
    final dir = defaultDir(env);
    final stash = env['RPM_KEYRING'] == '0' ? null : KeyStash.detect(dir);
    return HostStore(dir, stash: stash);
  }

  /// `$RPM_HOME`, else `$XDG_DATA_HOME/rpm`, else `~/.local/share/rpm` on
  /// Linux and macOS, `%LOCALAPPDATA%\RPM` on Windows (or an existing
  /// `%USERPROFILE%\.local\share\rpm` from an earlier build).
  static Directory defaultDir(Map<String, String> env) {
    final h = env['RPM_HOME'];
    if (h != null && h.isNotEmpty) return Directory(h);
    final xdg = env['XDG_DATA_HOME'];
    if (xdg != null && xdg.isNotEmpty) return Directory('$xdg/rpm');
    if (Platform.isWindows) {
      final profile = env['USERPROFILE'];
      if (profile != null) {
        final old = Directory('$profile\\.local\\share\\rpm');
        if (File('${old.path}\\host.json').existsSync()) return old;
      }
      final local = env['LOCALAPPDATA'];
      if (local != null && local.isNotEmpty) return Directory('$local\\RPM');
    }
    final home = env['HOME'] ?? env['USERPROFILE'];
    if (home == null) {
      throw StoreException('cannot find home directory; set RPM_HOME');
    }
    return Directory('$home/.local/share/rpm');
  }

  File get _hostFile => File('${dir.path}/host.json');
  File get _keeperFile => File('${dir.path}/keeper.json');
  File get _indexFile => File('${dir.path}/index.json');
  File get _sessionFile => File('${dir.path}/session.json');

  /// The session token the phone handed out last (clone detection: a copy
  /// of this folder falls behind and the phone blocks the key).
  SessionTokens get sessionTokens => _StoreTokens(this);
  Directory get _blobs => Directory('${dir.path}/blobs');

  static void _chmod(String path, String mode) {
    if (Platform.isWindows) return;
    final r = Process.runSync('chmod', [mode, path]);
    if (r.exitCode != 0) throw StoreException('chmod $mode $path failed');
  }

  void _ensureDirs() {
    for (final d in [dir, _blobs]) {
      if (!d.existsSync()) d.createSync(recursive: true);
      _chmod(d.path, '700');
    }
  }

  /// Atomic write with 0600 set before any content lands.
  void _writeSecure(File f, List<int> bytes) {
    _ensureDirs();
    final tmp = File('${f.path}.tmp$pid');
    tmp.writeAsBytesSync(const [], flush: true);
    _chmod(tmp.path, '600');
    tmp.writeAsBytesSync(bytes, flush: true);
    tmp.renameSync(f.path);
  }

  Map<String, dynamic>? _readJson(File f) {
    if (!f.existsSync()) return null;
    try {
      return jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    } catch (_) {
      throw StoreException('corrupt ${f.path}');
    }
  }

  void _writeJson(File f, Object j) => _writeSecure(
    f,
    utf8.encode(const JsonEncoder.withIndent('  ').convert(j)),
  );

  (NoiseKeyPair, String)? _identity;

  /// Loads or creates the host identity. With a keyring ([stash]) the
  /// private key is kept there and host.json only names it, so a copy of
  /// this folder holds no key. An older host.json with the key inside is
  /// moved into the keyring the first time it is read.
  Future<(NoiseKeyPair, String)> hostIdentity({String? defaultName}) async {
    final cached = _identity;
    if (cached != null) return cached;
    final j = _readJson(_hostFile);
    if (j != null) {
      final name = j['name'] as String;
      final priv = j['priv'];
      if (priv is String) {
        final kp = await NoiseKeyPair.fromPrivate(hexDecode(priv));
        await _saveIdentity(kp, name); // into the keyring, if there is one
        return _identity = (kp, name);
      }
      final id = j['key_id'] as String?;
      final st = stash;
      if (id == null || st == null || j['keyring'] != st.name) {
        throw StoreException(
          'this computer\'s key is in the ${j['keyring'] ?? 'OS'} keyring, '
          'which is not available here',
        );
      }
      final hex = await st.load(id);
      if (hex == null) {
        throw StoreException(
          'could not read this computer\'s key from the ${st.name} keyring. '
          'Is it unlocked? (Logging in normally unlocks it.)',
        );
      }
      return _identity = (await NoiseKeyPair.fromPrivate(hexDecode(hex)), name);
    }
    final kp = await NoiseKeyPair.generate();
    final name = defaultName ?? Platform.localHostname;
    await _saveIdentity(kp, name);
    return _identity = (kp, name);
  }

  /// Where the private key is kept: `keyring:<name>` or `file`.
  String get keyLocation {
    final j = _readJson(_hostFile);
    final k = j?['keyring'];
    return k is String ? 'keyring:$k' : 'file';
  }

  Future<void> _saveIdentity(NoiseKeyPair kp, String name) async {
    final st = stash;
    if (st != null) {
      final old = _readJson(_hostFile)?['key_id'];
      final id = old is String ? old : hexEncode(_randomBytes(12));
      if (await st.save(id, hexEncode(kp.priv))) {
        _writeJson(_hostFile, {
          'v': 2,
          'keyring': st.name,
          'key_id': id,
          'name': name,
        });
        return;
      }
    }
    _writeJson(_hostFile, {'v': 1, 'priv': hexEncode(kp.priv), 'name': name});
  }

  Future<void> setHostName(String name) async {
    final (kp, _) = await hostIdentity();
    final j = _readJson(_hostFile)!;
    _writeJson(_hostFile, {...j, 'name': name});
    _identity = (kp, name);
  }

  KeeperInfo? get keeper {
    final j = _readJson(_keeperFile);
    return j == null ? null : KeeperInfo.fromJson(j);
  }

  set keeper(KeeperInfo? k) {
    if (k == null) {
      if (_keeperFile.existsSync()) _keeperFile.deleteSync();
      return;
    }
    _writeJson(_keeperFile, k.toJson());
  }

  List<IndexEntry> get index {
    final j = _readJson(_indexFile);
    if (j == null) return [];
    return [
      for (final e in (j['entries'] as List))
        IndexEntry.fromJson((e as Map).cast()),
    ];
  }

  /// When entries last changed, and when the last backup was written.
  DateTime? get changedAt => _time('changed');
  DateTime? get backedUpAt => _time('backed_up');
  DateTime? _time(String k) {
    final v = _readJson(_indexFile)?[k];
    return v is String ? DateTime.parse(v) : null;
  }

  /// True when there are entries no backup holds yet.
  bool get backupStale {
    final c = changedAt, b = backedUpAt;
    return index.isNotEmpty && (b == null || (c != null && c.isAfter(b)));
  }

  void _saveIndex(List<IndexEntry> entries, {bool changed = true}) {
    final old = _readJson(_indexFile);
    _writeJson(_indexFile, {
      'v': 1,
      'changed': changed
          ? DateTime.now().toUtc().toIso8601String()
          : old?['changed'],
      'backed_up': old?['backed_up'],
      'entries': [for (final e in entries) e.toJson()],
    });
  }

  void updateEntry(IndexEntry e) =>
      _saveIndex([for (final x in index) x.id == e.id ? e : x]);

  /// The entry's recovery wrap: from the blob header, else the index.
  Uint8List? recoveryWrapOf(IndexEntry e) {
    final f = _blobFile(e.id);
    if (!f.existsSync()) return e.recoveryWrap;
    try {
      final (h, _) = parseBlobHeader(f.readAsBytesSync());
      return h.recoveryWrap ?? e.recoveryWrap;
    } on BlobFormatException {
      return e.recoveryWrap;
    }
  }

  /// Writes every entry (index + blobs) to one file, 0600. Not included:
  /// this computer's key (host.json) and the pairing (keeper.json), so the
  /// file alone cannot talk to the phone; a new computer pairs afresh.
  /// Everything secret in it is encrypted; labels, types, URLs and tags
  /// are readable.
  int writeBackup(File out) {
    final entries = index;
    final j = {
      'rpm_backup': 1,
      'created': DateTime.now().toUtc().toIso8601String(),
      'entries': [
        for (final e in entries)
          {...e.toJson(), 'blob': base64Encode(readBlob(e.id))},
      ],
    };
    final tmp = File('${out.path}.tmp$pid');
    tmp.writeAsBytesSync(const [], flush: true);
    _chmod(tmp.path, '600');
    tmp.writeAsStringSync(jsonEncode(j), flush: true);
    tmp.renameSync(out.path);
    final old = _readJson(_indexFile) ?? {'v': 1, 'entries': []};
    _writeJson(_indexFile, {
      ...old,
      'backed_up': DateTime.now().toUtc().toIso8601String(),
    });
    return entries.length;
  }

  /// Loads a backup into an EMPTY store (a new or wiped computer).
  int restoreBackup(File f) {
    if (index.isNotEmpty) {
      throw StoreException(
        'this computer already has entries; restore a backup only into an '
        'empty store (RPM_HOME)',
      );
    }
    final Map<String, dynamic> j;
    try {
      j = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    } catch (_) {
      throw StoreException('${f.path} is not an RPM backup');
    }
    if (j['rpm_backup'] != 1 || j['entries'] is! List) {
      throw StoreException('${f.path} is not an RPM backup');
    }
    final entries = <IndexEntry>[];
    for (final raw in (j['entries'] as List).cast<Map>()) {
      final m = raw.cast<String, dynamic>();
      final e = IndexEntry.fromJson(m);
      final blob = base64Decode(m['blob'] as String);
      final (h, _) = parseBlobHeader(blob);
      if (hexEncode(h.entryId) != e.id || h.type != e.type) {
        throw StoreException(
          'backup entry "${e.label}" does not match its blob',
        );
      }
      _writeSecure(_blobFile(e.id), blob);
      entries.add(e);
    }
    _saveIndex(entries);
    // What was just restored is, by definition, in a backup.
    final cur = _readJson(_indexFile)!;
    _writeJson(_indexFile, {...cur, 'backed_up': cur['changed']});
    return entries.length;
  }

  File _blobFile(String id) {
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(id)) {
      throw StoreException('bad entry id');
    }
    return File('${_blobs.path}/$id.rpmblob');
  }

  void addEntry(IndexEntry e, Uint8List blob) {
    _writeSecure(_blobFile(e.id), blob);
    _saveIndex([...index.where((x) => x.id != e.id), e]);
  }

  Uint8List readBlob(String id) {
    final f = _blobFile(id);
    if (!f.existsSync()) throw StoreException('blob for $id missing');
    return f.readAsBytesSync();
  }

  void removeEntry(String id) {
    final f = _blobFile(id);
    if (f.existsSync()) f.deleteSync();
    _saveIndex(index.where((x) => x.id != id).toList());
  }

  /// Exact label (case-insensitive) or unique id prefix (>= 4 hex chars).
  IndexEntry resolve(String query) {
    final all = index;
    final byLabel = all
        .where((e) => e.label.toLowerCase() == query.toLowerCase())
        .toList();
    if (byLabel.length == 1) return byLabel.single;
    if (byLabel.length > 1) {
      throw StoreException(
        'label "$query" is ambiguous; use an id prefix: ${byLabel.map((e) => e.id.substring(0, 8)).join(', ')}',
      );
    }
    if (query.length >= 4 && RegExp(r'^[0-9a-f]+$').hasMatch(query)) {
      final byId = all.where((e) => e.id.startsWith(query)).toList();
      if (byId.length == 1) return byId.single;
      if (byId.length > 1) {
        throw StoreException('id prefix "$query" is ambiguous');
      }
    }
    throw StoreException('no entry "$query" (see `realpm ls`)');
  }
}

class _StoreTokens implements SessionTokens {
  final HostStore s;
  _StoreTokens(this.s);
  @override
  String? read() => s._readJson(s._sessionFile)?['token'] as String?;
  @override
  Future<void> write(String token) async =>
      s._writeJson(s._sessionFile, {'v': 1, 'token': token});
}

Uint8List _randomBytes(int n) {
  final r = Random.secure();
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

/// An OS keyring for the host private key.
abstract class KeyStash {
  String get name;
  Future<bool> save(String id, String secret);
  Future<String?> load(String id);

  /// The OS keyring: Secret Service through `secret-tool` on Linux (when
  /// installed), the login keychain on macOS, DPAPI on Windows (sealed key
  /// kept in [dir]/host.key).
  static KeyStash? detect(Directory dir) {
    if (Platform.isMacOS) {
      return MacKeychainStash.available() ? MacKeychainStash() : null;
    }
    if (Platform.isWindows) {
      return DpapiStash.available()
          ? DpapiStash(File('${dir.path}${Platform.pathSeparator}host.key'))
          : null;
    }
    if (!Platform.isLinux) return null;
    try {
      // No arguments: prints usage, exit 2. Missing: ProcessException.
      Process.runSync('secret-tool', const []);
      return SecretToolStash();
    } on ProcessException {
      return null;
    }
  }
}

/// Linux Secret Service via `secret-tool` (package libsecret-tools). The
/// secret goes over stdin, never on the command line.
class SecretToolStash implements KeyStash {
  final String exe;
  SecretToolStash({this.exe = 'secret-tool'});

  @override
  String get name => 'secret-service';

  List<String> _attrs(String id) => ['app', 'rpm', 'key', id];

  @override
  Future<bool> save(String id, String secret) async {
    try {
      final p = await Process.start(exe, [
        'store',
        '--label=RPM computer key',
        ..._attrs(id),
      ]);
      p.stdin.write(secret);
      await p.stdin.close();
      final out = p.stdout.drain<void>();
      final err = p.stderr.drain<void>();
      final code = await p.exitCode.timeout(const Duration(seconds: 20));
      await out;
      await err;
      return code == 0 && await load(id) == secret;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<String?> load(String id) async {
    try {
      final r = await Process.run(exe, [
        'lookup',
        ..._attrs(id),
      ]).timeout(const Duration(seconds: 20));
      final v = (r.stdout as String).trim();
      return r.exitCode == 0 && v.isNotEmpty ? v : null;
    } catch (_) {
      return null;
    }
  }
}
