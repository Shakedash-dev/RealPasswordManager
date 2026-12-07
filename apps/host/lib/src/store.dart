import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:rps_core/rps_core.dart';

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

  IndexEntry({
    required this.id,
    required this.label,
    required this.type,
    this.tags = const [],
    this.url,
    required this.created,
    this.release = Release.host,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'label': label,
    'type': typeToWire(type),
    'tags': tags,
    'url': ?url,
    'created': created.toUtc().toIso8601String(),
    'release': releaseToWire(release),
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

  KeeperInfo(
    this.name,
    this.pub, {
    this.relay,
    this.h2k,
    this.k2h,
    this.address,
  });

  bool get viaRelay => relay != null && h2k != null && k2h != null;

  Map<String, dynamic> toJson() => {
    'name': name,
    'pub': hexEncode(pub),
    if (relay != null) 'relay': relay,
    if (h2k != null) 'h2k': h2k,
    if (k2h != null) 'k2h': k2h,
    if (address != null) 'addr': address,
  };
  static KeeperInfo fromJson(Map<String, dynamic> j) => KeeperInfo(
    j['name'] as String,
    hexDecode(j['pub'] as String),
    relay: j['relay'] as String?,
    h2k: j['h2k'] as String?,
    k2h: j['k2h'] as String?,
    address: j['addr'] as String?,
  );
}

/// `$RPS_HOME` (default `~/.local/share/rps`):
///   host.json    host Noise static key + name   (0600)
///   keeper.json  paired keeper pub + relay topics (0600)
///   index.json   labels/types/urls, no secrets   (0600)
///   `blobs/<id>.rpsblob`                          (0600)
class HostStore {
  final Directory dir;
  HostStore(this.dir);

  static HostStore fromEnv(Map<String, String> env) {
    final h = env['RPS_HOME'];
    if (h != null && h.isNotEmpty) return HostStore(Directory(h));
    final xdg = env['XDG_DATA_HOME'];
    final home = env['HOME'] ?? env['USERPROFILE'];
    if (xdg != null && xdg.isNotEmpty) {
      return HostStore(Directory('$xdg/rps'));
    }
    if (home == null) {
      throw StoreException('cannot find home directory; set RPS_HOME');
    }
    return HostStore(Directory('$home/.local/share/rps'));
  }

  File get _hostFile => File('${dir.path}/host.json');
  File get _keeperFile => File('${dir.path}/keeper.json');
  File get _indexFile => File('${dir.path}/index.json');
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

  /// Loads or creates the host identity.
  Future<(NoiseKeyPair, String)> hostIdentity({String? defaultName}) async {
    final j = _readJson(_hostFile);
    if (j != null) {
      return (
        await NoiseKeyPair.fromPrivate(hexDecode(j['priv'] as String)),
        j['name'] as String,
      );
    }
    final kp = await NoiseKeyPair.generate();
    final name = defaultName ?? Platform.localHostname;
    _writeJson(_hostFile, {'v': 1, 'priv': hexEncode(kp.priv), 'name': name});
    return (kp, name);
  }

  Future<void> setHostName(String name) async {
    final (kp, _) = await hostIdentity();
    _writeJson(_hostFile, {'v': 1, 'priv': hexEncode(kp.priv), 'name': name});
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

  void _saveIndex(List<IndexEntry> entries) => _writeJson(_indexFile, {
    'v': 1,
    'entries': [for (final e in entries) e.toJson()],
  });

  File _blobFile(String id) {
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(id)) {
      throw StoreException('bad entry id');
    }
    return File('${_blobs.path}/$id.rpsblob');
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
    throw StoreException('no entry "$query" (see `rps ls`)');
  }
}
