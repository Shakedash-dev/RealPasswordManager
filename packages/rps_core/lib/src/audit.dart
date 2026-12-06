import 'dart:convert';

import 'package:cryptography/cryptography.dart';

import 'protocol.dart' show hexEncode;

/// One thing the keeper did or refused. No secret material, ever.
class AuditEvent {
  final DateTime time;
  final String action; // create reveal show totp delete pair connect
  final String outcome; // approved denied rate_limited mismatch ... rejected
  final String? host; // name from pairing record
  final String? hostKey; // first 16 hex of host static key
  final String? label; // from registry
  final String? entryId;
  final String? detail;

  AuditEvent({
    required this.time,
    required this.action,
    required this.outcome,
    this.host,
    this.hostKey,
    this.label,
    this.entryId,
    this.detail,
  });

  Map<String, dynamic> toJson() => {
    't': time.toUtc().toIso8601String(),
    'a': action,
    'o': outcome,
    'h': ?host,
    'hk': ?hostKey,
    'l': ?label,
    'e': ?entryId,
    'd': ?detail,
  };

  static AuditEvent fromJson(Map<String, dynamic> j) => AuditEvent(
    time: DateTime.parse(j['t'] as String),
    action: j['a'] as String,
    outcome: j['o'] as String,
    host: j['h'] as String?,
    hostKey: j['hk'] as String?,
    label: j['l'] as String?,
    entryId: j['e'] as String?,
    detail: j['d'] as String?,
  );
}

class AuditRecord {
  final AuditEvent event;
  final String prev;
  final String hash;
  AuditRecord(this.event, this.prev, this.hash);

  Map<String, dynamic> toJson() => {
    ...event.toJson(),
    'prev': prev,
    'hash': hash,
  };
  static AuditRecord fromJson(Map<String, dynamic> j) => AuditRecord(
    AuditEvent.fromJson(j),
    j['prev'] as String,
    j['hash'] as String,
  );
}

Future<String> _hash(String prev, AuditEvent e) async => hexEncode(
  (await Sha256().hash(utf8.encode('$prev|${jsonEncode(e.toJson())}'))).bytes,
);

/// Append-only, hash-chained activity log kept on the phone. Chaining makes
/// silent edits or deletions in the middle detectable; it does not stop an
/// attacker with full control of the phone from rewriting the whole file.
class AuditLog {
  final int maxRecords;
  final List<AuditRecord> records;
  AuditLog({this.maxRecords = 2000, List<AuditRecord>? records})
    : records = records ?? [];

  static const genesis = '0000000000000000';

  String get head => records.isEmpty ? genesis : records.last.hash;

  Future<AuditRecord> append(AuditEvent e) async {
    final prev = head;
    final r = AuditRecord(e, prev, await _hash(prev, e));
    records.add(r);
    if (records.length > maxRecords) {
      records.removeRange(0, records.length - maxRecords);
    }
    return r;
  }

  /// True if every record hashes correctly and links to the one before.
  /// The first retained record's `prev` is taken on trust (older ones may
  /// have been rotated out).
  static Future<bool> verify(List<AuditRecord> rs) async {
    for (var i = 0; i < rs.length; i++) {
      if (i > 0 && rs[i].prev != rs[i - 1].hash) return false;
      if (await _hash(rs[i].prev, rs[i].event) != rs[i].hash) return false;
    }
    return true;
  }

  String toJsonl() => records.map((r) => jsonEncode(r.toJson())).join('\n');

  static AuditLog fromJsonl(String s, {int maxRecords = 2000}) => AuditLog(
    maxRecords: maxRecords,
    records: [
      for (final line in const LineSplitter().convert(s))
        if (line.trim().isNotEmpty)
          AuditRecord.fromJson(jsonDecode(line) as Map<String, dynamic>),
    ],
  );
}
