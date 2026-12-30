import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// A free public server from the VPN Gate project (University of Tsukuba).
class VpnServer {
  final String host;
  final String ip;
  final int score;
  final int ping;
  final int speed; // bits per second
  final String country;
  final String countryCode;
  final int sessions;
  final String configBase64;

  const VpnServer({
    required this.host,
    required this.ip,
    required this.score,
    required this.ping,
    required this.speed,
    required this.country,
    required this.countryCode,
    required this.sessions,
    required this.configBase64,
  });

  double get mbps => speed / 1000000;

  String get flag {
    final cc = countryCode.toUpperCase();
    if (cc.length != 2) return '🌐';
    return String.fromCharCodes(cc.codeUnits.map((c) => 0x1F1E6 + c - 65));
  }

  Map<String, dynamic> toJson() => {
        'host': host,
        'ip': ip,
        'score': score,
        'ping': ping,
        'speed': speed,
        'country': country,
        'cc': countryCode,
        'sessions': sessions,
        'cfg': configBase64,
      };

  factory VpnServer.fromJson(Map<String, dynamic> j) => VpnServer(
        host: j['host'] as String,
        ip: j['ip'] as String,
        score: j['score'] as int,
        ping: j['ping'] as int,
        speed: j['speed'] as int,
        country: j['country'] as String,
        countryCode: j['cc'] as String,
        sessions: j['sessions'] as int,
        configBase64: j['cfg'] as String,
      );

  /// The .ovpn file, patched to work with the modern OpenVPN engine.
  String buildConfig() {
    final raw = utf8.decode(base64.decode(configBase64), allowMalformed: true);
    final lines = raw.replaceAll('\r\n', '\n').split('\n').map((l) {
      final t = l.trim();
      if (t.startsWith('cipher ') || t.startsWith('ncp-')) return '# $l';
      return l;
    }).join('\n');
    return '$lines\n'
        '# --- added by Free VPN for modern OpenVPN ---\n'
        'data-ciphers AES-128-CBC:AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305:AES-256-CBC\n'
        'data-ciphers-fallback AES-128-CBC\n'
        'tls-cipher DEFAULT:@SECLEVEL=0\n';
  }

  bool get needsAuth =>
      utf8.decode(base64.decode(configBase64), allowMalformed: true)
          .contains('auth-user-pass');
}

/// Parses the CSV returned by https://www.vpngate.net/api/iphone/ .
List<VpnServer> parseVpnGateCsv(String text) {
  final lines = text
      .split(RegExp(r'\r?\n'))
      .where((l) => l.isNotEmpty && !l.startsWith('*'))
      .toList();
  if (lines.isEmpty) return [];
  final header = lines.first.replaceFirst('#', '').split(',');
  int idx(String name) => header.indexOf(name);
  final iHost = idx('HostName'),
      iIp = idx('IP'),
      iScore = idx('Score'),
      iPing = idx('Ping'),
      iSpeed = idx('Speed'),
      iCountry = idx('CountryLong'),
      iCc = idx('CountryShort'),
      iSessions = idx('NumVpnSessions'),
      iCfg = idx('OpenVPN_ConfigData_Base64');
  if (iCfg < 0) return [];

  final servers = <VpnServer>[];
  for (final line in lines.skip(1)) {
    // No field except Message contains commas in practice; the config is
    // always the last column, so split and take it from the end.
    final f = line.split(',');
    if (f.length < header.length) continue;
    final cfg = f.last.trim();
    if (cfg.isEmpty) continue;
    int n(int i) => i < 0 ? 0 : int.tryParse(f[i]) ?? 0;
    servers.add(VpnServer(
      host: f[iHost],
      ip: f[iIp],
      score: n(iScore),
      ping: n(iPing),
      speed: n(iSpeed),
      country: f[iCountry].isEmpty ? 'Unknown' : f[iCountry],
      countryCode: f[iCc],
      sessions: n(iSessions),
      configBase64: cfg,
    ));
  }
  servers.sort((a, b) => b.score.compareTo(a.score));
  return servers;
}

// Where the server list comes from, in order:
//  1. The official VPN Gate API: always the freshest, servers change daily
//  2. GitHub copy, for networks where vpngate.net is blocked. It is only as
//     fresh as the last run of .github/workflows/update-vpn-servers.yml
//  3. The last list this phone downloaded
//  4. The list built into the APK (assets/servers.csv)
const _apiUrls = [
  'https://www.vpngate.net/api/iphone/',
  'http://www.vpngate.net/api/iphone/',
  'https://github.com/momoelmasry44-cpu/awesome-freellm-apis/releases/download/vpn-servers/servers.csv',
];
const _cacheKey = 'servers_cache_v1';
const _bundledAsset = 'assets/servers.csv';

class ServerResult {
  final List<VpnServer> servers;

  /// null = fresh from the internet, otherwise where the list came from.
  final String? source;
  ServerResult(this.servers, this.source);
  bool get fromCache => source != null;
}

Future<ServerResult> loadServers() async {
  final prefs = await SharedPreferences.getInstance();
  for (final url in _apiUrls) {
    try {
      final res = await http
          .get(Uri.parse(url), headers: {'User-Agent': 'FreeVPN/1.0'})
          .timeout(Duration(seconds: url.contains('vpngate.net') ? 10 : 30));
      if (res.statusCode != 200) continue;
      var servers = await compute(
          parseVpnGateCsv, utf8.decode(res.bodyBytes, allowMalformed: true));
      if (servers.isNotEmpty && !url.contains('vpngate.net')) {
        // The GitHub copy can be older than this APK, so offer both lists;
        // measuring from the phone sorts out the servers that are gone.
        servers = mergeServers(
            servers,
            await compute(
                parseVpnGateCsv, await rootBundle.loadString(_bundledAsset)));
      }
      if (servers.isNotEmpty) {
        await prefs.setString(
            _cacheKey, jsonEncode(servers.map((s) => s.toJson()).toList()));
        return ServerResult(servers, null);
      }
    } catch (_) {
      // try the next source
    }
  }
  final cached = prefs.getString(_cacheKey);
  if (cached != null) {
    final list = (jsonDecode(cached) as List)
        .map((e) => VpnServer.fromJson(e as Map<String, dynamic>))
        .toList();
    if (list.isNotEmpty) return ServerResult(list, 'نسخة محفوظة');
  }
  final bundled = await rootBundle.loadString(_bundledAsset);
  final list = await compute(parseVpnGateCsv, bundled);
  if (list.isEmpty) throw Exception('تعذر تحميل السيرفرات، تأكد من الإنترنت');
  return ServerResult(list, 'سيرفرات مدمجة');
}

/// Both lists without duplicates; [first] wins when a server is in both.
List<VpnServer> mergeServers(List<VpnServer> first, List<VpnServer> second) {
  final hosts = first.map((s) => s.host).toSet();
  return [...first, ...second.where((s) => hosts.add(s.host))];
}

/// Host and port to test, or null for UDP servers (a UDP port does not answer
/// a plain connection attempt, so it cannot be measured this way).
({String host, int port})? tcpEndpoint(VpnServer server) {
  final config = utf8.decode(base64.decode(server.configBase64),
      allowMalformed: true);
  if (!RegExp(r'^\s*proto\s+tcp', multiLine: true).hasMatch(config)) {
    return null;
  }
  final m = RegExp(r'^\s*remote\s+(\S+)\s+(\d+)', multiLine: true)
      .firstMatch(config);
  return m == null ? null : (host: m[1]!, port: int.parse(m[2]!));
}

/// Measures, from this phone, how long each TCP server takes to answer.
/// Servers that are down or blocked map to null; UDP servers are left out.
Future<Map<String, int?>> measureServers(List<VpnServer> servers,
    {Duration timeout = const Duration(seconds: 3)}) async {
  final results = <String, int?>{};
  final queue = [...servers];
  Future<void> worker() async {
    while (queue.isNotEmpty) {
      final server = queue.removeAt(0);
      final target = tcpEndpoint(server);
      if (target == null) continue;
      final watch = Stopwatch()..start();
      try {
        final socket =
            await Socket.connect(target.host, target.port, timeout: timeout);
        results[server.host] = watch.elapsedMilliseconds;
        socket.destroy();
      } catch (_) {
        results[server.host] = null;
      }
    }
  }

  await Future.wait(List.generate(50, (_) => worker()));
  return results;
}

/// Fastest first: measured servers by response time plus a penalty for a slow
/// or crowded line, then unmeasured (UDP) ones, then those that did not answer.
List<VpnServer> rankServers(List<VpnServer> servers, Map<String, int?> pings) {
  double cost(VpnServer s) {
    if (!pings.containsKey(s.host)) return 1e6;
    final ping = pings[s.host];
    if (ping == null) return 1e9;
    final mbpsPerUser = s.mbps / (s.sessions + 1);
    return ping + 1000 / (mbpsPerUser < 1 ? 1 : mbpsPerUser);
  }

  // Ties keep the VPN Gate order (List.sort is not stable).
  final order = {for (final (i, s) in servers.indexed) s: i};
  return [...servers]..sort((a, b) {
      final c = cost(a).compareTo(cost(b));
      return c != 0 ? c : order[a]!.compareTo(order[b]!);
    });
}
