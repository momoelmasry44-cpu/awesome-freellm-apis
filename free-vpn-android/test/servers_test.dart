import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:free_vpn/servers.dart';

void main() {
  test('parses the VPN Gate CSV and patches the config', () {
    final cfg = base64.encode(utf8.encode(
        'client\r\ndev tun\r\nremote 1.2.3.4 1194\r\ncipher AES-128-CBC\r\n'));
    const header = '#HostName,IP,Score,Ping,Speed,CountryLong,CountryShort,'
        'NumVpnSessions,Uptime,TotalUsers,TotalTraffic,LogType,Operator,'
        'Message,OpenVPN_ConfigData_Base64';
    final csv = '*vpn_servers\r\n$header\r\n'
        'a,1.2.3.4,100,10,5000000,Japan,JP,3,1,1,1,2weeks,op,,$cfg\r\n'
        'b,5.6.7.8,900,20,9000000,Korea Republic of,KR,3,1,1,1,2weeks,op,,$cfg\r\n'
        '*\r\n';
    final servers = parseVpnGateCsv(csv);
    expect(servers.map((s) => s.host), ['b', 'a']);
    expect(servers.first.flag, '🇰🇷');
    final ovpn = servers.first.buildConfig();
    expect(ovpn, contains('# cipher AES-128-CBC'));
    expect(ovpn, contains('data-ciphers-fallback AES-128-CBC'));
    expect(servers.first.needsAuth, isFalse);
  });

  VpnServer make(String host, String proto, int port,
          {int speed = 100000000, int sessions = 0}) =>
      VpnServer(
        host: host, ip: '127.0.0.1', score: 0, ping: 0, speed: speed,
        country: 'X', countryCode: 'XX', sessions: sessions,
        configBase64: base64
            .encode(utf8.encode('proto $proto\r\nremote 127.0.0.1 $port\r\n')),
      );

  test('measures live servers and marks dead ones', () async {
    final live = await ServerSocket.bind('127.0.0.1', 0);
    final closed = await ServerSocket.bind('127.0.0.1', 0);
    final deadPort = closed.port;
    await closed.close();
    final r = await measureServers([
      make('live', 'tcp', live.port),
      make('dead', 'tcp', deadPort),
      make('udp', 'udp', 1194),
    ]);
    await live.close();
    expect(r['live'], isNotNull);
    expect(r.containsKey('dead') && r['dead'] == null, isTrue);
    expect(r.containsKey('udp'), isFalse);
  });

  test('ranks fast first, then unmeasured, then dead', () {
    final servers = [
      make('dead', 'tcp', 1),
      make('udp', 'udp', 1),
      make('far', 'tcp', 1),
      make('crowded', 'tcp', 1, sessions: 99),
      make('near', 'tcp', 1),
    ];
    final ranked = rankServers(servers,
        {'dead': null, 'far': 300, 'near': 90, 'crowded': 90});
    expect(ranked.map((s) => s.host), ['near', 'far', 'crowded', 'udp', 'dead']);
  });

  test('merges two lists without duplicates', () {
    final merged = mergeServers([make('a', 'tcp', 1), make('b', 'tcp', 1)],
        [make('b', 'tcp', 2), make('c', 'tcp', 2)]);
    expect(merged.map((s) => s.host), ['a', 'b', 'c']);
    expect(tcpEndpoint(merged[1])!.port, 1);
  });
}
