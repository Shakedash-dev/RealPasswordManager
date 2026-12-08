import 'dart:typed_data';

import 'blob.dart';
import 'protocol.dart';

/// Entry policy. Lives on the phone only; the host cannot change it.
class Policy {
  final Release release;
  final AuthLevel auth;
  final int minIntervalSeconds;
  const Policy({
    this.release = Release.host,
    this.auth = AuthLevel.biometric,
    this.minIntervalSeconds = 0,
  });

  static Policy defaultFor(SecretType t) => switch (t) {
    SecretType.seedPhrase => const Policy(release: Release.phoneOnly),
    _ => const Policy(),
  };

  Map<String, dynamic> toJson() => {
    'release': releaseToWire(release),
    'auth': authToWire(auth),
    'min_interval': minIntervalSeconds,
  };

  static Policy fromJson(Map<String, dynamic> j) => Policy(
    release: releaseFromWire(j['release']),
    auth: authFromWire(j['auth']),
    minIntervalSeconds: (j['min_interval'] as num?)?.toInt() ?? 0,
  );

  Policy copyWith({
    Release? release,
    AuthLevel? auth,
    int? minIntervalSeconds,
  }) => Policy(
    release: release ?? this.release,
    auth: auth ?? this.auth,
    minIntervalSeconds: minIntervalSeconds ?? this.minIntervalSeconds,
  );
}

class EntryRecord {
  final Uint8List id;
  final String label;
  final SecretType type;
  Policy policy;
  final DateTime created;
  final String createdBy; // host static pub hex

  /// The DEK wrapped by this phone's Keystore key, kept here for entries
  /// restored from the recovery phrase: the blob on the computer still
  /// carries the old phone's wrap, and is not rewritten. Null = use the
  /// blob's header.
  final Uint8List? wrappedDek;

  EntryRecord({
    required this.id,
    required this.label,
    required this.type,
    required this.policy,
    required this.created,
    required this.createdBy,
    this.wrappedDek,
  });

  String get idHex => hexEncode(id);

  /// Keystore alias. Derived from the id so the registry is the only index.
  String get alias => 'rpm_e_$idHex';

  Map<String, dynamic> toJson() => {
    'id': idHex,
    'label': label,
    'type': typeToWire(type),
    'policy': policy.toJson(),
    'created': created.toUtc().toIso8601String(),
    'created_by': createdBy,
    if (wrappedDek != null) 'wrapped_dek': hexEncode(wrappedDek!),
  };

  static EntryRecord fromJson(Map<String, dynamic> j) => EntryRecord(
    id: hexDecode(j['id'] as String),
    label: j['label'] as String,
    type: typeFromWire(j['type']),
    policy: Policy.fromJson((j['policy'] as Map).cast()),
    created: DateTime.parse(j['created'] as String),
    createdBy: j['created_by'] as String,
    wrappedDek: j['wrapped_dek'] == null
        ? null
        : hexDecode(j['wrapped_dek'] as String),
  );
}

class TrustedHost {
  final Uint8List pub;
  String name;
  final DateTime pairedAt;

  /// Relay topics for this host (host->keeper, keeper->host), chosen by the
  /// host at pairing. Null for hosts paired over direct TCP.
  final String? relayIn;
  final String? relayOut;
  TrustedHost({
    required this.pub,
    required this.name,
    required this.pairedAt,
    this.relayIn,
    this.relayOut,
  });

  String get pubHex => hexEncode(pub);

  Map<String, dynamic> toJson() => {
    'pub': pubHex,
    'name': name,
    'paired_at': pairedAt.toUtc().toIso8601String(),
    if (relayIn != null) 'relay_in': relayIn,
    if (relayOut != null) 'relay_out': relayOut,
  };

  static TrustedHost fromJson(Map<String, dynamic> j) => TrustedHost(
    pub: hexDecode(j['pub'] as String),
    name: j['name'] as String,
    pairedAt: DateTime.parse(j['paired_at'] as String),
    relayIn: j['relay_in'] as String?,
    relayOut: j['relay_out'] as String?,
  );
}

/// Persistent keeper state (no secrets, no keys). The app stores it in its
/// private data dir. Losing it orphans the Keystore keys.
class KeeperState {
  final Map<String, EntryRecord> entries;
  final Map<String, TrustedHost> hosts;

  /// Optional recovery PUBLIC key (32 bytes). When set, new blobs carry a
  /// recovery wrap. The private key never touches the phone's storage.
  Uint8List? recoveryPub;

  KeeperState({
    Map<String, EntryRecord>? entries,
    Map<String, TrustedHost>? hosts,
    this.recoveryPub,
  }) : entries = entries ?? {},
       hosts = hosts ?? {};

  Map<String, dynamic> toJson() => {
    'v': 1,
    'entries': [for (final e in entries.values) e.toJson()],
    'hosts': [for (final h in hosts.values) h.toJson()],
    if (recoveryPub != null) 'recovery_pub': hexEncode(recoveryPub!),
  };

  static KeeperState fromJson(Map<String, dynamic> j) {
    if (j['v'] != 1) throw const FormatException('unsupported state version');
    final rp = j['recovery_pub'];
    final s = KeeperState(
      recoveryPub: rp == null ? null : hexDecode(rp as String),
    );
    for (final e in (j['entries'] as List)) {
      final r = EntryRecord.fromJson((e as Map).cast());
      s.entries[r.idHex] = r;
    }
    for (final h in (j['hosts'] as List)) {
      final t = TrustedHost.fromJson((h as Map).cast());
      s.hosts[t.pubHex] = t;
    }
    return s;
  }
}
