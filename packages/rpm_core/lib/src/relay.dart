import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'framing.dart';
import 'keeper.dart';
import 'ntfy.dart' show RelayException;
import 'pair_code.dart';

/// Relay transport (ARCHITECTURE.md section 5, PROTOCOL.md "Relay transport").
///
/// The relay is an untrusted pub/sub pipe: it only ever carries the bytes of
/// the existing framed Noise connection, split into small text messages.

const defaultRelay = 'https://ntfy.sh';

/// Raw bytes per relay message. base64 + JSON envelope stays under ntfy's
/// 4096-byte message limit.
const relayChunkBytes = 2400;

/// One message seen on a subscription.
class RelayEvent {
  final String topic;
  final String body;

  /// The relay's message id and time (Unix seconds), when it gives them.
  final String? id;
  final int? time;
  RelayEvent(this.topic, this.body, {this.id, this.time});
}

abstract class RelaySubscription {
  /// Completes once the relay confirmed the subscription, so messages
  /// published after this point are delivered.
  Future<void> get ready;
  Stream<RelayEvent> get events;
  Future<void> close();
}

abstract class Relay {
  /// [cache]: the relay keeps a copy for subscribers that connect later
  /// (for a phone that only listens while its app is open, see
  /// [RelayCatchUp]). Off by default: only live subscribers get it.
  Future<void> publish(String topic, String body, {bool cache = false});

  /// [since]: also deliver cached messages from that point, as the relay
  /// understands it (ntfy: a Unix time in seconds, a message id or `all`).
  RelaySubscription subscribe(List<String> topics, {String? since});

  /// Opens the connection publishes will use (TCP + TLS) ahead of time, so
  /// the first publish does not pay for it. Best effort.
  Future<void> warm();
}

final _topicRe = RegExp(r'^rpm-[a-z2-7]{26}$');
bool isRelayTopic(Object? t) => t is String && _topicRe.hasMatch(t);

String _b32(List<int> b) {
  const a = 'abcdefghijklmnopqrstuvwxyz234567';
  var buf = 0, bits = 0;
  final out = StringBuffer();
  for (final x in b) {
    buf = (buf << 8) | x;
    bits += 8;
    while (bits >= 5) {
      bits -= 5;
      out.write(a[(buf >> bits) & 31]);
    }
    buf &= (1 << bits) - 1;
  }
  if (bits > 0) out.write(a[(buf << (5 - bits)) & 31]);
  return out.toString();
}

Uint8List _rand(int n) =>
    Uint8List.fromList(SecretKeyData.random(length: n).bytes);

/// A fresh random topic: 128 bits, `rpm-` + 26 base32 characters.
String randomRelayTopic() => 'rpm-${_b32(_rand(16)).substring(0, 26)}';

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

/// Pairing invite shown by the computer: a 16-character code (80 bits) and
/// the relay. psk and the pairing topic are both derived from the code, so
/// the typed form is just the code.
class PairInvite {
  final String code; // normalized, 16 chars
  final String relay;
  PairInvite(String code, {this.relay = defaultRelay})
    : code = normalizePairCode(code);

  static PairInvite generate({String relay = defaultRelay}) =>
      PairInvite(pairCodeFromBytes(_rand(10)), relay: relay);

  /// QR text: `rpm2:CODE`, or `rpm2:CODE@https://relay` for a custom relay.
  String toQr() => relay == defaultRelay ? 'rpm2:$code' : 'rpm2:$code@$relay';

  /// Accepts the QR text or a typed code (default relay).
  static PairInvite parse(String s, {String relay = defaultRelay}) {
    s = s.trim();
    if (s.toLowerCase().startsWith('rpm2:')) {
      final rest = s.substring(5);
      final at = rest.indexOf('@');
      if (at < 0) return PairInvite(rest, relay: relay);
      final r = rest.substring(at + 1);
      final u = Uri.tryParse(r);
      if (u == null || (u.scheme != 'https' && u.scheme != 'http')) {
        throw const FormatException('bad relay in pairing code');
      }
      return PairInvite(rest.substring(0, at), relay: r);
    }
    return PairInvite(s, relay: relay);
  }

  Future<List<int>> _h(String label) async =>
      (await Sha256().hash([...utf8.encode(label), ...utf8.encode(code)]))
          .bytes;

  Future<Uint8List> psk() async =>
      Uint8List.fromList(await _h('rpm-pair-psk-v2|'));

  /// Base pairing topic; `-h` carries host->keeper, `-k` keeper->host.
  Future<String> topic() async =>
      'rpm-${_b32(await _h('rpm-pair-topic-v2|')).substring(0, 26)}';
}

/// Message on the relay: `{"v":2,"s":sid,"n":seq,"d":base64,"c":close}`.
class _Msg {
  final String sid;
  final int seq;
  final Uint8List data;
  final bool close;
  _Msg(this.sid, this.seq, this.data, this.close);

  String encode() => jsonEncode({
    'v': 2,
    's': sid,
    'n': seq,
    'd': base64Encode(data),
    if (close) 'c': true,
  });

  static _Msg? decode(String body) {
    try {
      final j = jsonDecode(body);
      if (j is! Map || j['v'] != 2) return null;
      final sid = j['s'], n = j['n'], d = j['d'];
      if (sid is! String || sid.length != 16 || n is! int || n < 0) {
        return null;
      }
      if (d is! String) return null;
      final data = base64Decode(d);
      if (data.length > relayChunkBytes) return null;
      return _Msg(sid, n, data, j['c'] == true);
    } catch (_) {
      return null;
    }
  }
}

/// One direction-pair byte tunnel for one session id.
class _Pipe {
  final Relay relay;
  final String outTopic;
  final String sid;
  final _in = StreamController<List<int>>();
  final _pending = BytesBuilder(copy: false);
  bool _flushQueued = false;
  bool _closed = false;
  int _outSeq = 0;
  int _inSeq = 0;
  int? _closeAt;
  final _ooo = <int, _Msg>{};
  Future<void> _sending = Future.value();
  final int maxBuffered;

  /// Whether close() tells the other side. Only the host does: the keeper
  /// saves a relay message per command and the host knows when it is done.
  final bool announceClose;

  /// Told about each publish outcome (the keeper shows relay trouble).
  final void Function(Object? error)? onPublish;

  /// Ask the relay to keep copies (host to a phone that wakes on open).
  final bool cache;

  _Pipe(
    this.relay,
    this.outTopic,
    this.sid, {
    this.announceClose = true,
    this.onPublish,
    this.cache = false,
  }) : maxBuffered = 256;

  Stream<List<int>> get input => _in.stream;

  void write(List<int> b) {
    if (_closed) return;
    _pending.add(b);
    if (!_flushQueued) {
      _flushQueued = true;
      scheduleMicrotask(_flush);
    }
  }

  void _flush() {
    _flushQueued = false;
    final bytes = _pending.takeBytes();
    for (var i = 0; i < bytes.length; i += relayChunkBytes) {
      final end = i + relayChunkBytes > bytes.length
          ? bytes.length
          : i + relayChunkBytes;
      _send(_Msg(sid, _outSeq++, Uint8List.sublistView(bytes, i, end), false));
    }
  }

  /// Publishes run in parallel: the receiver puts chunks back in order by
  /// sequence number, so waiting for one POST before the next would only add
  /// a round trip per message.
  void _send(_Msg m) {
    final f = () async {
      if (_in.isClosed && !m.close) return;
      try {
        await relay.publish(outTopic, m.encode(), cache: cache);
        onPublish?.call(null);
      } catch (e) {
        onPublish?.call(e);
        if (!_in.isClosed) {
          _in.addError(e);
          await _in.close();
        }
      }
    }();
    final prev = _sending;
    _sending = Future.wait([prev, f]).then((_) {});
  }

  void onMessage(_Msg m) {
    if (_in.isClosed || m.seq < _inSeq) return;
    if (_ooo.length >= maxBuffered) {
      _in.addError(FramingException('relay: too many out-of-order chunks'));
      _in.close();
      return;
    }
    _ooo[m.seq] = m;
    while (_ooo.containsKey(_inSeq)) {
      final x = _ooo.remove(_inSeq)!;
      _inSeq++;
      if (x.close) {
        _closeAt = x.seq;
        break;
      }
      if (x.data.isNotEmpty) _in.add(x.data);
    }
    if (_closeAt != null) _in.close();
  }

  Future<void> close() async {
    if (_closed) return;
    if (_flushQueued) _flush();
    _closed = true;
    // A session that never sent anything closes silently: an unknown host
    // must not get a single byte back from the keeper.
    if (announceClose && _outSeq > 0) {
      _send(_Msg(sid, _outSeq++, Uint8List(0), true));
    }
    await _sending.timeout(const Duration(seconds: 10), onTimeout: () {});
    if (!_in.isClosed) await _in.close();
  }
}

String _newSid() => _hex(_rand(8));

/// Host side: opens one session to the keeper over the relay. Subscribes to
/// [inTopic] first, so the keeper's answer cannot arrive before we listen.
Future<FramedConnection> relayConnect(
  Relay relay, {
  required String outTopic,
  required String inTopic,
  Duration readyTimeout = const Duration(seconds: 15),
  bool cache = false,
}) async {
  final sid = _newSid();
  final sub = relay.subscribe([inTopic]);
  // In parallel with the subscription: open the publish connection.
  final warming = relay.warm().catchError((_) {});
  await sub.ready.timeout(readyTimeout);
  await warming;
  final pipe = _Pipe(relay, outTopic, sid, cache: cache);
  final s = sub.events.listen(
    (e) {
      if (e.topic != inTopic) return;
      final m = _Msg.decode(e.body);
      if (m != null && m.sid == sid) pipe.onMessage(m);
    },
    onError: (Object e) {
      if (!pipe._in.isClosed) {
        pipe._in.addError(e);
        pipe._in.close();
      }
    },
  );
  return FramedConnection(
    pipe.input,
    pipe.write,
    close: () async {
      await pipe.close();
      await s.cancel();
      await sub.close();
    },
  );
}

/// Host side, long-lived: one subscription to [inTopic] and one warm
/// publish connection shared by every session, so a session costs no
/// subscribe and no TLS handshake. Sessions are told apart by their id.
/// The desktop app keeps one; the CLI uses [relayConnect].
class RelayDialer {
  final Relay relay;
  final String outTopic;
  final String inTopic;
  final Duration readyTimeout;

  /// Messages to the phone are cached on the relay (it wakes on open).
  final bool cache;
  RelaySubscription? _sub;
  StreamSubscription<RelayEvent>? _events;
  Future<void>? _ready;
  final _pipes = <String, _Pipe>{};

  RelayDialer(
    this.relay, {
    required this.outTopic,
    required this.inTopic,
    this.readyTimeout = const Duration(seconds: 15),
    this.cache = false,
  });

  /// Whether the shared subscription is up (or coming up).
  bool get open => _ready != null;

  Future<void> _ensure() {
    final r = _ready;
    if (r != null) return r;
    final sub = relay.subscribe([inTopic]);
    _sub = sub;
    void fail(Object e) {
      if (!identical(_sub, sub)) return;
      _drop(e);
    }

    _events = sub.events.listen(
      (e) {
        if (e.topic != inTopic) return;
        final m = _Msg.decode(e.body);
        if (m != null) _pipes[m.sid]?.onMessage(m);
      },
      onError: fail,
      onDone: () => fail(RelayException('relay closed the stream')),
    );
    final ready = Future.wait([
      sub.ready.timeout(readyTimeout),
      relay.warm().catchError((_) {}),
    ]).then((_) {});
    _ready = ready;
    ready.catchError((Object e) => fail(e));
    return ready;
  }

  void _drop(Object e) {
    final sub = _sub, ev = _events;
    _sub = null;
    _events = null;
    _ready = null;
    for (final p in _pipes.values) {
      if (!p._in.isClosed) {
        p._in.addError(e);
        p._in.close();
      }
    }
    _pipes.clear();
    ev?.cancel();
    sub?.close();
  }

  /// Opens a session. Brings the shared subscription up first if needed.
  Future<FramedConnection> connect() async {
    await _ensure();
    final sid = _newSid();
    final pipe = _Pipe(relay, outTopic, sid, cache: cache);
    _pipes[sid] = pipe;
    return FramedConnection(
      pipe.input,
      pipe.write,
      close: () async {
        await pipe.close();
        _pipes.remove(sid);
      },
    );
  }

  /// Drops the shared subscription; the next [connect] opens a new one.
  /// For when the phone did not answer: the stream may be silently dead
  /// (sleep, network change).
  void reset() => _drop(RelayException('reset'));

  Future<void> close() async => _drop(RelayException('closed'));
}

/// Where a keeper that only listens while its app is open (iPhone) picked
/// up last time. On every (re)subscribe it asks the relay for what was
/// cached since then, at most [maxAge] back, and skips relay message ids it
/// has already handled, so a request sent while the app was closed is
/// answered when it opens, and none is handled twice.
class RelayCatchUp {
  /// Older requests are ignored: the computer stops waiting before this.
  final Duration maxAge;

  /// Relay message ids already handled, with their time (Unix seconds).
  final Map<String, int> seen;

  /// Called after [seen] changed, to persist it.
  final void Function(Map<String, int> seen)? onChanged;

  final DateTime Function() now;

  RelayCatchUp({
    this.maxAge = const Duration(seconds: 90),
    Map<String, int>? seen,
    this.onChanged,
    DateTime Function()? now,
  }) : seen = seen ?? {},
       now = now ?? DateTime.now;

  int get _nowSec => now().millisecondsSinceEpoch ~/ 1000;

  /// The `since` to subscribe with: maxAge back.
  String get since => '${_nowSec - maxAge.inSeconds}';

  /// Whether to handle this event (new and recent); records it.
  bool admit(RelayEvent e) {
    final id = e.id;
    if (id == null) return true; // a relay without ids: live only
    if (seen.containsKey(id)) return false;
    final t = e.time ?? _nowSec;
    final cutoff = _nowSec - maxAge.inSeconds;
    seen[id] = t;
    seen.removeWhere((_, v) => v < cutoff - 60);
    onChanged?.call(seen);
    return t >= cutoff;
  }
}

/// Keeper side: subscribes to the host->keeper topic of every paired host
/// (plus the pairing topic while an invite is open) and hands each new
/// session to [Keeper.serve].
class RelayKeeperListener {
  final Relay relay;
  final Keeper keeper;
  final int maxSessionsPerTopic;

  /// Called with true/false when the relay subscription comes up or drops.
  final void Function(bool online)? onStatus;

  /// Set for a keeper that only listens while its app is open.
  final RelayCatchUp? catchUp;

  RelaySubscription? _sub;
  StreamSubscription<RelayEvent>? _events;
  Map<String, String> _routes = {};
  String? _pairIn, _pairOut;
  final _sessions = <String, _Pipe>{};
  bool _running = false;
  int _backoff = 1;
  Timer? _retry;
  bool online = false;

  /// The last relay publish failure (e.g. the relay's daily quota), cleared
  /// by the next successful publish. Without it a refused reply is invisible
  /// on the phone: the computer just sees no answer.
  Object? lastError;

  RelayKeeperListener(
    this.relay,
    this.keeper, {
    this.maxSessionsPerTopic = 8,
    this.onStatus,
    this.catchUp,
  });

  /// The app came back to the front: the old stream is likely dead (the
  /// OS froze it), so subscribe again now instead of waiting for a retry.
  Future<void> wake() async {
    if (!_running) return;
    _backoff = 1;
    await refresh(force: true);
  }

  Map<String, String> _computeRoutes() => {
    for (final h in keeper.state.hosts.values)
      if (h.relayIn != null && h.relayOut != null) h.relayIn!: h.relayOut!,
    if (_pairIn != null && keeper.activeOffer != null) _pairIn!: _pairOut!,
  };

  Future<void> start() async {
    _running = true;
    keeper.addHostsListener(_onHostsChanged);
    await refresh(force: true);
  }

  Future<void> _onHostsChanged() => refresh();

  /// Re-subscribes if the set of topics changed (new host, removed host,
  /// pairing opened or closed).
  Future<void> refresh({bool force = false}) async {
    if (!_running) return;
    final r = _computeRoutes();
    final same =
        r.length == _routes.length &&
        r.entries.every((e) => _routes[e.key] == e.value);
    if (same && !force && _sub != null) return;
    _routes = r;
    await _resubscribe();
  }

  /// Opens the new subscription first and closes the old one only once the
  /// new one is ready, so no message falls into a gap (the relay keeps no
  /// copies). Duplicates during the overlap are dropped by sequence number.
  Future<void> _resubscribe() async {
    _retry?.cancel();
    final oldSub = _sub, oldEvents = _events;
    _sub = null;
    _events = null;
    Future<void> dropOld() async {
      await oldEvents?.cancel();
      await oldSub?.close();
    }

    if (!_running || _routes.isEmpty) {
      await dropOld();
      if (_running) _setOnline(true); // nothing to listen to; not an error
      return;
    }
    final sub = relay.subscribe(_routes.keys.toList(), since: catchUp?.since);
    _sub = sub;
    _events = sub.events.listen(
      _onEvent,
      onError: (Object _) {
        if (identical(_sub, sub)) _scheduleRetry();
      },
      onDone: () {
        if (identical(_sub, sub)) _scheduleRetry();
      },
    );
    try {
      await sub.ready.timeout(const Duration(seconds: 20));
      _backoff = 1;
      _setOnline(true);
    } catch (_) {
      if (identical(_sub, sub)) _scheduleRetry();
    } finally {
      await dropOld();
    }
  }

  void _publishResult(Object? e) {
    if (e == null && lastError == null) return;
    lastError = e;
    onStatus?.call(online);
  }

  void _setOnline(bool v) {
    if (online == v) return;
    online = v;
    onStatus?.call(v);
  }

  void _scheduleRetry() {
    if (!_running) return;
    // onError and onDone both fire for one failure: schedule once.
    if (_retry?.isActive ?? false) return;
    _setOnline(false);
    _retry?.cancel();
    _retry = Timer(Duration(seconds: _backoff), () {
      _resubscribe();
    });
    _backoff = (_backoff * 2).clamp(1, 30);
  }

  void _onEvent(RelayEvent e) {
    final out = _routes[e.topic];
    if (out == null) return;
    if (catchUp != null && !catchUp!.admit(e)) return;
    final m = _Msg.decode(e.body);
    if (m == null) return;
    final key = '${e.topic}/${m.sid}';
    var pipe = _sessions[key];
    if (pipe == null) {
      if (m.seq != 0 || m.close) return; // not a session start
      final mine = _sessions.keys
          .where((k) => k.startsWith('${e.topic}/'))
          .toList();
      if (mine.length >= maxSessionsPerTopic) {
        // The oldest is most likely one whose close message never came (the
        // CLI exited first); it would otherwise linger until idle timeout.
        final old = _sessions.remove(mine.first)!;
        if (!old._in.isClosed) old._in.close();
      }
      pipe = _Pipe(
        relay,
        out,
        m.sid,
        announceClose: false,
        onPublish: _publishResult,
      );
      _sessions[key] = pipe;
      final p = pipe;
      keeper
          .serve(FramedConnection(p.input, p.write, close: p.close))
          .whenComplete(() {
            _sessions.remove(key);
            refresh();
          });
    }
    pipe.onMessage(m);
  }

  /// Relay pairing step 2: listen on the invite's topic and announce this
  /// keeper's public key to the computer waiting there.
  Future<void> openInvite(PairInvite invite) async {
    final base = await invite.topic();
    _pairIn = '$base-h';
    _pairOut = '$base-k';
    await keeper.acceptInvite(invite);
    await refresh(force: true);
    try {
      await relay.publish(
        _pairOut!,
        jsonEncode({'v': 2, 'keeper_pub': _hex(keeper.staticKey.pub)}),
      );
      _publishResult(null);
    } catch (e) {
      _publishResult(e);
      rethrow;
    }
  }

  Future<void> stop() async {
    _running = false;
    keeper.removeHostsListener(_onHostsChanged);
    _retry?.cancel();
    await _events?.cancel();
    await _sub?.close();
    for (final p in _sessions.values.toList()) {
      await p.close();
    }
    _sessions.clear();
    _setOnline(false);
  }
}

/// Host side of relay pairing: waits on the invite topic for the keeper's
/// public key (unauthenticated; the IKpsk2 handshake that follows proves it).
class InviteWaiter {
  final RelaySubscription _sub;
  final String inTopic;
  final String outTopic;
  final _keys = StreamController<Uint8List>();
  late final StreamSubscription<RelayEvent> _s;

  InviteWaiter._(this._sub, this.inTopic, this.outTopic) {
    _s = _sub.events.listen((e) {
      if (e.topic != inTopic) return;
      try {
        final j = jsonDecode(e.body);
        if (j is Map && j['v'] == 2 && j['keeper_pub'] is String) {
          final k = j['keeper_pub'] as String;
          if (k.length == 64) {
            _keys.add(
              Uint8List.fromList([
                for (var i = 0; i < 64; i += 2)
                  int.parse(k.substring(i, i + 2), radix: 16),
              ]),
            );
          }
        }
      } catch (_) {}
    });
  }

  static Future<InviteWaiter> open(Relay relay, PairInvite invite) async {
    final base = await invite.topic();
    final sub = relay.subscribe(['$base-k']);
    await sub.ready.timeout(const Duration(seconds: 15));
    return InviteWaiter._(sub, '$base-k', '$base-h');
  }

  /// Keeper keys as they are announced (normally one).
  Stream<Uint8List> get keeperKeys => _keys.stream;

  Future<void> close() async {
    await _s.cancel();
    await _sub.close();
    // Not awaited: a paused listener (StreamIterator) would never let the
    // done event through, and nobody needs to wait for it.
    unawaited(_keys.close());
  }
}

/// In-process relay for tests: same semantics as ntfy, including the cache
/// for messages published with `cache: true` and `since` (Unix seconds or
/// `all`).
class MemoryRelay implements Relay {
  final _subs = <_MemSub>{};
  final _cached = <RelayEvent>[];
  int published = 0;
  int _id = 0;
  final int maxBody;
  DateTime Function() now;
  MemoryRelay({this.maxBody = 4096, DateTime Function()? now})
    : now = now ?? DateTime.now;

  /// When set, publishes to topics it accepts throw this (quota, outage).
  Object? Function(String topic)? failWith;

  @override
  Future<void> warm() async {}

  @override
  Future<void> publish(String topic, String body, {bool cache = false}) async {
    final f = failWith?.call(topic);
    if (f != null) throw f;
    if (utf8.encode(body).length > maxBody) {
      throw StateError('relay: message too large');
    }
    published++;
    final e = RelayEvent(
      topic,
      body,
      id: '${++_id}',
      time: now().millisecondsSinceEpoch ~/ 1000,
    );
    if (cache) _cached.add(e);
    await Future<void>.delayed(Duration.zero);
    for (final s in _subs.toList()) {
      if (s.topics.contains(topic)) s._c.add(e);
    }
  }

  @override
  RelaySubscription subscribe(List<String> topics, {String? since}) {
    final s = _MemSub(this, topics.toSet());
    _subs.add(s);
    if (since != null) {
      final t = since == 'all' ? 0 : int.parse(since);
      final old = _cached
          .where((e) => s.topics.contains(e.topic) && e.time! >= t)
          .toList();
      scheduleMicrotask(() {
        for (final e in old) {
          if (!s._c.isClosed) s._c.add(e);
        }
      });
    }
    return s;
  }

  /// Drops every live subscription (simulates the relay going away).
  Future<void> disconnectAll() async {
    for (final s in _subs.toList()) {
      await s._c.close();
    }
    _subs.clear();
  }
}

class _MemSub implements RelaySubscription {
  final MemoryRelay _r;
  final Set<String> topics;
  final _c = StreamController<RelayEvent>.broadcast();
  _MemSub(this._r, this.topics);
  @override
  Future<void> get ready => Future.value();
  @override
  Stream<RelayEvent> get events => _c.stream;
  @override
  Future<void> close() async {
    _r._subs.remove(this);
    if (!_c.isClosed) await _c.close();
  }
}

/// Latency model of a real relay, for measuring round trips in tests: every
/// HTTP request costs [rtt]; the first publish and every subscription also
/// pay [connectCost] (TCP + TLS for a new connection). A message is delivered
/// to subscribers one [rtt] after publish starts (client to relay to the
/// other side). Not a benchmark of ntfy.sh itself.
class SlowRelay implements Relay {
  final Relay inner;
  final Duration rtt;
  final Duration connectCost;
  bool _publishWarm = false;
  int subscribes = 0;
  int publishes = 0;

  SlowRelay(this.inner, {required this.rtt, Duration? connectCost})
    : connectCost = connectCost ?? rtt * 2;

  @override
  Future<void> publish(String topic, String body, {bool cache = false}) async {
    publishes++;
    if (!_publishWarm) {
      _publishWarm = true;
      await Future<void>.delayed(connectCost);
    }
    final delivered = Future<void>.delayed(
      rtt,
      () => inner.publish(topic, body, cache: cache),
    );
    await Future<void>.delayed(rtt);
    await delivered;
  }

  /// Opens the publish connection ahead of time (what a warm-up request
  /// does on a real relay).
  @override
  Future<void> warm() async {
    if (_publishWarm) return;
    _publishWarm = true;
    await Future<void>.delayed(connectCost + rtt);
  }

  bool get warmed => _publishWarm;

  @override
  RelaySubscription subscribe(List<String> topics, {String? since}) {
    subscribes++;
    return _SlowSub(inner.subscribe(topics, since: since), connectCost + rtt);
  }
}

class _SlowSub implements RelaySubscription {
  final RelaySubscription inner;
  final Future<void> _ready;
  _SlowSub(this.inner, Duration delay)
    : _ready = Future.wait([inner.ready, Future<void>.delayed(delay)])
          .then((_) {});
  @override
  Future<void> get ready => _ready;
  @override
  Stream<RelayEvent> get events => inner.events;
  @override
  Future<void> close() => inner.close();
}
