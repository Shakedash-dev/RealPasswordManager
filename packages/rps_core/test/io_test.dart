import 'dart:convert';
import 'dart:io';

import 'package:rps_core/io.dart';
import 'package:rps_core/rps_core.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  test('pair, create, reveal over real TCP on localhost', () async {
    final rig = await Rig.create();
    final server = await KeeperServer.bind(rig.keeper, address: '127.0.0.1');
    addTearDown(server.close);
    final offer = rig.keeper.startPairing(address: '127.0.0.1:${server.port}');
    final q = PairingOffer.parseQr(offer.toQr());
    final (host, port) = parseAddress(q.addr);
    final hk = await NoiseKeyPair.generate();
    final (pc, _) = await RpsClient.pair(
      await connectTcp(host, port),
      hostKey: hk,
      keeperPub: q.pub,
      psk: q.psk,
      hostName: 'tcp-host',
    );
    await pc.close();

    final c = await RpsClient.connect(
      await connectTcp(host, port),
      hostKey: hk,
      keeperPub: q.pub,
    );
    final r = await c.request(Op.create, {
      'type': 'password',
      'label': 'L',
    }, body: b('over-tcp'));
    final back = await c.request(Op.reveal, {
      'entry_id': r.json['entry_id'],
    }, body: r.body);
    expect(utf8.decode(back.body), 'over-tcp');
    await c.close();
  });

  test('connection cap', () async {
    final rig = await Rig.create();
    final server = await KeeperServer.bind(
      rig.keeper,
      address: '127.0.0.1',
      maxConnections: 1,
    );
    addTearDown(server.close);
    final s1 = await Socket.connect('127.0.0.1', server.port);
    addTearDown(s1.destroy);
    await Future<void>.delayed(Duration(milliseconds: 50));
    final s2 = await Socket.connect('127.0.0.1', server.port);
    // Second socket is closed by the server immediately.
    await expectLater(s2.drain<void>(), completes);
  });

  test('parseAddress', () {
    expect(parseAddress('192.168.1.2:7787'), ('192.168.1.2', 7787));
    expect(parseAddress('[::1]:80'), ('::1', 80));
    for (final bad in ['host', 'h:0', 'h:70000', ':1']) {
      expect(() => parseAddress(bad), throwsFormatException, reason: bad);
    }
  });
}
