/// dart:io glue: TCP listener for the keeper, TCP connect for the host.
library;

import 'dart:async';
import 'dart:io';

import 'rps_core.dart';

export 'src/ntfy.dart';

/// Wraps a socket as a [FramedConnection].
FramedConnection framedSocket(Socket s) {
  s.setOption(SocketOption.tcpNoDelay, true);
  return FramedConnection(
    s,
    s.add,
    close: () async {
      try {
        await s.flush();
      } catch (_) {}
      s.destroy();
    },
  );
}

Future<FramedConnection> connectTcp(
  String host,
  int port, {
  Duration timeout = const Duration(seconds: 10),
}) async {
  return framedSocket(await Socket.connect(host, port, timeout: timeout));
}

/// Parses "host:port" (IPv6 as "[::1]:port").
(String, int) parseAddress(String a) {
  final m = RegExp(r'^\[?([^\]]+?)\]?:(\d{1,5})$').firstMatch(a.trim());
  final port = m == null ? null : int.tryParse(m.group(2)!);
  if (m == null || port == null || port < 1 || port > 65535) {
    throw FormatException('bad address "$a", expected host:port');
  }
  return (m.group(1)!, port);
}

/// TCP listener that hands each connection to [Keeper.serve].
class KeeperServer {
  final Keeper keeper;
  final ServerSocket _server;
  final int maxConnections;
  final _active = <Socket>{};

  KeeperServer._(this.keeper, this._server, this.maxConnections) {
    _server.listen(_onSocket);
  }

  static Future<KeeperServer> bind(
    Keeper keeper, {
    Object address = '0.0.0.0',
    int port = 0,
    int maxConnections = 8,
  }) async {
    final s = await ServerSocket.bind(address, port);
    return KeeperServer._(keeper, s, maxConnections);
  }

  int get port => _server.port;
  InternetAddress get address => _server.address;

  void _onSocket(Socket s) {
    if (_active.length >= maxConnections) {
      s.destroy();
      return;
    }
    _active.add(s);
    keeper.serve(framedSocket(s)).whenComplete(() => _active.remove(s));
  }

  Future<void> close() async {
    await _server.close();
    for (final s in _active.toList()) {
      s.destroy();
    }
  }
}
