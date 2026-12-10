import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'relay.dart';

class RelayException implements Exception {
  final String message;
  RelayException(this.message);
  @override
  String toString() => 'RelayException: $message';
}

/// [Relay] over an ntfy server (https://ntfy.sh by default).
///
/// Publish: `POST {base}/{topic}` with `Cache: no` (the server keeps no copy;
/// `Cache: yes` only for a phone that wakes on open) and `Firebase: no` (not
/// forwarded to Google push). Subscribe: streaming
/// `GET {base}/{t1,t2}/json[?since=...]`, one JSON object per line.
class NtfyRelay implements Relay {
  final Uri base;
  final HttpClient _http;

  /// No line (ntfy sends keepalives every ~45 s) for this long = dead stream.
  final Duration idleTimeout;

  NtfyRelay(
    String url, {
    HttpClient? client,
    this.idleTimeout = const Duration(seconds: 100),
  }) : base = Uri.parse(url.endsWith('/') ? url : '$url/'),
       _http = client ?? HttpClient() {
    _http.connectionTimeout = const Duration(seconds: 15);
    _http.userAgent = 'rpm/1';
  }

  Uri _u(String path) => base.resolve(path);

  @override
  Future<void> publish(String topic, String body, {bool cache = false}) async {
    for (var attempt = 0; ; attempt++) {
      final req = await _http.postUrl(_u(topic));
      req.headers
        ..set('Cache', cache ? 'yes' : 'no')
        ..set('Firebase', 'no')
        ..contentType = ContentType('text', 'plain', charset: 'utf-8');
      req.add(utf8.encode(body));
      final resp = await req.close().timeout(const Duration(seconds: 20));
      final text = await utf8.decoder.bind(resp).join();
      if (resp.statusCode >= 200 && resp.statusCode < 300) return;
      final why = _ntfyError(text);
      if (why.contains('daily')) {
        throw RelayException('relay daily quota reached ($why)');
      }
      if (resp.statusCode == 429 && attempt < 3) {
        final wait = int.tryParse(resp.headers.value('retry-after') ?? '') ?? 2;
        await Future<void>.delayed(Duration(seconds: wait.clamp(1, 20)));
        continue;
      }
      throw RelayException(
        'publish failed: HTTP ${resp.statusCode}${why.isEmpty ? '' : ' ($why)'}',
      );
    }
  }

  bool _warm = false;

  /// A cheap request that leaves a kept-alive connection in the pool for
  /// the publishes that follow.
  @override
  Future<void> warm() async {
    if (_warm) return;
    _warm = true;
    try {
      final req = await _http.getUrl(_u('v1/health'));
      final resp = await req.close().timeout(const Duration(seconds: 10));
      await resp.drain<void>();
    } catch (_) {
      _warm = false;
    }
  }

  @override
  RelaySubscription subscribe(List<String> topics, {String? since}) =>
      _NtfySub(this, topics, since).._start();

  void close() => _http.close(force: true);
}

String _ntfyError(String body) {
  try {
    final j = jsonDecode(body);
    if (j is Map && j['error'] is String) return j['error'] as String;
  } catch (_) {}
  return '';
}

class _NtfySub implements RelaySubscription {
  final NtfyRelay _r;
  final List<String> topics;
  final String? since;
  final _ready = Completer<void>();
  final _events = StreamController<RelayEvent>.broadcast();
  HttpClientRequest? _req;
  StreamSubscription<String>? _lines;
  Timer? _idle;
  bool _closed = false;

  _NtfySub(this._r, this.topics, this.since);

  @override
  Future<void> get ready => _ready.future;
  @override
  Stream<RelayEvent> get events => _events.stream;

  void _kick() {
    _idle?.cancel();
    _idle = Timer(_r.idleTimeout, () => _fail(RelayException('relay idle')));
  }

  Future<void> _start() async {
    try {
      final q = since == null
          ? ''
          : '?since=${Uri.encodeQueryComponent(since!)}';
      final req = await _r._http.getUrl(_r._u('${topics.join(',')}/json$q'));
      _req = req;
      final resp = await req.close();
      if (resp.statusCode != 200) {
        await resp.drain<void>();
        throw RelayException('subscribe failed: HTTP ${resp.statusCode}');
      }
      _kick();
      _lines = resp
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(
            _onLine,
            onError: (Object e) => _fail(e),
            onDone: () => _fail(RelayException('relay closed the stream')),
          );
    } catch (e) {
      _fail(e);
    }
  }

  void _onLine(String line) {
    _kick();
    if (line.trim().isEmpty) return;
    final Object? j;
    try {
      j = jsonDecode(line);
    } catch (_) {
      return;
    }
    if (j is! Map) return;
    switch (j['event']) {
      case 'open':
        if (!_ready.isCompleted) _ready.complete();
      case 'message':
        final t = j['topic'], m = j['message'], id = j['id'], time = j['time'];
        if (t is String && m is String && !_events.isClosed) {
          _events.add(
            RelayEvent(
              t,
              m,
              id: id is String ? id : null,
              time: time is num ? time.toInt() : null,
            ),
          );
        }
    }
  }

  void _fail(Object e) {
    if (_closed) return;
    if (!_ready.isCompleted) _ready.completeError(e);
    if (!_events.isClosed) {
      _events.addError(e);
      _events.close();
    }
    close();
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _idle?.cancel();
    // Cancelling the body stream closes the underlying connection.
    await _lines?.cancel();
    if (_lines == null) {
      try {
        _req?.abort();
      } catch (_) {}
    }
    if (!_events.isClosed) await _events.close();
    if (!_ready.isCompleted) {
      _ready.completeError(RelayException('subscription closed'));
      _ready.future.ignore();
    }
  }
}

/// Minimal ntfy-compatible server for tests and local development: caches
/// messages unless `Cache: no`, `since` as Unix seconds or `all`, 4096-byte
/// message limit, optional rate limit. Not for production.
class FakeNtfyServer {
  final HttpServer _server;
  final _subs = <(Set<String>, Socket)>[];
  final _cache = <Map<String, Object?>>[];
  int _id = 0;
  int published = 0;
  final int maxBody;

  /// When set, every Nth publish gets a 429 with Retry-After: 1.
  int? throttleEvery;

  FakeNtfyServer._(this._server, this.maxBody) {
    // A request cut off by close() (a publish still in flight at the end of
    // a test) is not an error of the test.
    _server.listen((r) => _handle(r).catchError((Object _) {}));
  }

  static Future<FakeNtfyServer> start({int maxBody = 4096}) async =>
      FakeNtfyServer._(await HttpServer.bind('127.0.0.1', 0), maxBody);

  String get url => 'http://127.0.0.1:${_server.port}';

  String _line(Map<String, Object?> m) =>
      '${jsonEncode({'id': '${++_id}', 'time': DateTime.now().millisecondsSinceEpoch ~/ 1000, ...m})}\n';

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    if (req.method == 'GET' && path == '/v1/health') {
      req.response.write('{"healthy":true}');
      await req.response.close();
      return;
    }
    if (req.method == 'GET' && path.endsWith('/json')) {
      final topics = path
          .substring(1, path.length - 5)
          .split(',')
          .where((t) => t.isNotEmpty)
          .toSet();
      // The stream runs on the raw socket (body until close), so a relay
      // restart can cut exactly the subscriptions, on every OS.
      req.response
        ..headers.contentType = ContentType('application', 'x-ndjson')
        ..headers.chunkedTransferEncoding = false
        ..headers.set('connection', 'close');
      final sock = await req.response.detachSocket();
      final entry = (topics, sock);
      _subs.add(entry);
      sock.write(_line({'event': 'open', 'topic': topics.join(',')}));
      final since = req.uri.queryParameters['since'];
      if (since != null) {
        final t = since == 'all' ? 0 : int.parse(since);
        for (final m in _cache) {
          if (topics.contains(m['topic']) && (m['time'] as int) >= t) {
            sock.write('${jsonEncode(m)}\n');
          }
        }
      }
      await sock.flush();
      sock.listen(
        (_) {},
        onError: (_) {},
        onDone: () {
          _subs.remove(entry);
          sock.destroy();
        },
      );
      return;
    }
    if (req.method == 'POST' || req.method == 'PUT') {
      final body = await utf8.decoder.bind(req).join();
      if (throttleEvery != null && (published + 1) % throttleEvery! == 0) {
        published++;
        req.response
          ..statusCode = 429
          ..headers.set('Retry-After', '1');
        await req.response.close();
        return;
      }
      if (utf8.encode(body).length > maxBody) {
        req.response.statusCode = 413;
        await req.response.close();
        return;
      }
      published++;
      final topic = path.substring(1);
      final msg = jsonDecode(
        _line({'event': 'message', 'topic': topic, 'message': body}),
      ) as Map<String, Object?>;
      if (req.headers.value('cache') != 'no') _cache.add(msg);
      for (final (ts, sock) in _subs.toList()) {
        if (ts.contains(topic)) {
          // No flush per message: two publishes flushing one socket at once
          // throws, and the message would be lost. Writes queue in order.
          try {
            sock.write('${jsonEncode(msg)}\n');
          } catch (_) {}
        }
      }
      req.response.write(_line({'event': 'message', 'topic': topic}));
      await req.response.close();
      return;
    }
    req.response.statusCode = 404;
    await req.response.close();
  }

  /// Open subscriptions (tests).
  int get subscribers => _subs.length;

  /// Drops every open subscription (relay restart): their sockets are
  /// destroyed, which every OS reports to the client.
  Future<void> dropSubscribers() async {
    for (final (_, sock) in _subs.toList()) {
      sock.destroy();
    }
    _subs.clear();
  }

  Future<void> close() async {
    await dropSubscribers();
    await _server.close(force: true);
  }
}
