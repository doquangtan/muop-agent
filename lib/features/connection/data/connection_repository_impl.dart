import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/core/storage/local_config_store.dart';
import 'package:muop_agent/features/connection/domain/connection_entities.dart';
import 'package:muop_agent/features/connection/domain/connection_repository.dart';
import 'package:muop_agent/features/connection/domain/lan_scan.dart';
import 'package:muop_agent/features/connection/domain/saved_servers.dart';

/// Gửi Wake-on-LAN magic packet trực tiếp qua UDP broadcast trên nền tảng native.
/// Trên web [isSupported] là `false` để đảm bảo biên dịch và chạy an toàn.
class IoDirectWolSender implements DirectWolSender {
  const IoDirectWolSender();

  @override
  bool get isSupported => !kIsWeb;

  @override
  Future<void> sendMagicPacket({
    required List<int> packet,
    String? broadcastAddress,
    List<int> ports = const [9, 7],
  }) async {
    if (kIsWeb) {
      throw UnsupportedError(kWakeNeedRelayOnWebMessage);
    }
    final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    try {
      socket.broadcastEnabled = true;
      final targets = <String>{
        if (broadcastAddress != null && broadcastAddress.trim().isNotEmpty)
          broadcastAddress.trim(),
        '255.255.255.255',
      };
      var sentCount = 0;
      Object? lastError;
      for (final host in targets) {
        final ip = InternetAddress.tryParse(host);
        if (ip == null) continue;
        for (final port in ports) {
          try {
            final bytesSent = socket.send(packet, ip, port);
            if (bytesSent > 0) sentCount++;
          } catch (e) {
            lastError = e;
          }
        }
      }
      if (sentCount == 0) {
        throw lastError ?? StateError('Không gửi được gói đánh thức UDP');
      }
    } finally {
      socket.close();
    }
  }
}

class ConnectionRepositoryImpl
    implements ConnectionRepository, WakeServerRepository {
  final SocketGateway _gateway;
  final DirectWolSender _wolSender;
  String? _lastConnectAddress;
  StreamSubscription<bool>? _socketSyncSub;

  ConnectionRepositoryImpl(
    this._gateway, {
    DirectWolSender? wolSender,
  }) : _wolSender =
           wolSender ??
           (kIsWeb ? const StubDirectWolSender() : const IoDirectWolSender()) {
    _socketSyncSub = _gateway.statusStream.listen((connected) {
      if (!connected) return;
      final addr = (_lastConnectAddress ?? _gateway.connectedBaseUrl).trim();
      if (addr.isNotEmpty) {
        unawaited(syncServerWakeInfo(addr));
      }
    });
  }

  static const String _configFileName = 'muop_agent_remote_config.json';

  /// Hủy lắng nghe đồng bộ nội bộ nếu repository được đóng trong test.
  void dispose() {
    _socketSyncSub?.cancel();
    _socketSyncSub = null;
  }

  /// Đọc file cấu hình bền vững: `serverAddress` (địa chỉ đang dùng) và `servers` (danh sách đã kết nối).
  Future<Map<String, dynamic>> _readConfig() =>
      LocalConfigStore.readJson(_configFileName);

  /// Đọc và tự động migrate danh sách máy từ định dạng cũ (`List<String>`) sang `List<SavedServer>`.
  List<SavedServer> _savedEntries(Map<String, dynamic> config) =>
      migrateSavedServers(config['servers']);

  /// Tên máy đã nhớ: `serverNames` là map địa chỉ → hostname
  Map<String, String> _names(Map<String, dynamic> config) {
    final names = <String, String>{};
    final raw = config['serverNames'];
    if (raw is Map) {
      raw.forEach((key, value) {
        final name = '$value'.trim();
        if ('$key'.trim().isNotEmpty && name.isNotEmpty) {
          names['$key'.trim()] = name;
        }
      });
    }
    return names;
  }

  Future<void> _writeConfig(
    String address,
    List<SavedServer> servers,
    Map<String, String> names,
  ) => LocalConfigStore.writeJson(_configFileName, {
    'serverAddress': address,
    'servers': [for (final s in servers) s.toJson()],
    'serverNames': names,
    'updatedAt': DateTime.now().toIso8601String(),
  });

  @override
  Future<String> loadSavedServerAddress() async {
    final saved = '${(await _readConfig())['serverAddress'] ?? ''}'.trim();
    return saved.isNotEmpty ? saved : defaultHostAddress;
  }

  @override
  Future<void> saveServerAddress(String address) async {
    final clean = address.trim().isEmpty ? defaultHostAddress : address.trim();
    final config = await _readConfig();
    final known = List<SavedServer>.of(_savedEntries(config));
    final previous = '${config['serverAddress'] ?? ''}'.trim();
    if (previous.isNotEmpty && !known.any((s) => s.address == previous)) {
      known.add(SavedServer(address: previous));
    }
    await _writeConfig(clean, rememberServer(known, clean), _names(config));
  }

  @override
  Future<List<SavedServer>> loadSavedServerEntries() async {
    final config = await _readConfig();
    final servers = _savedEntries(config);
    final current = '${config['serverAddress'] ?? ''}'.trim();
    // Địa chỉ đang dùng luôn có trong danh sách (kể cả file cũ chưa có `servers`)
    if (current.isNotEmpty && !servers.any((s) => s.address == current)) {
      return rememberServer(servers, current);
    }
    return servers;
  }

  @override
  Future<List<String>> loadSavedServers() async {
    final entries = await loadSavedServerEntries();
    return [for (final s in entries) s.address];
  }

  @override
  Future<void> removeSavedServer(String address) async {
    final config = await _readConfig();
    final servers = forgetServer(_savedEntries(config), address);
    final names = _names(config)..remove(address.trim());
    final current = '${config['serverAddress'] ?? ''}'.trim();
    // Xóa địa chỉ đang dùng thì chuyển sang mục đầu còn lại (hoặc mặc định)
    final nextCurrent = current == address.trim()
        ? (servers.isNotEmpty ? servers.first.address : defaultHostAddress)
        : (current.isNotEmpty ? current : defaultHostAddress);
    await _writeConfig(nextCurrent, servers, names);
  }

  @override
  Future<Map<String, String>> loadServerNames() async =>
      _names(await _readConfig());

  @override
  Future<void> saveServerName(String address, String name) async {
    final clean = address.trim();
    final hostname = name.trim();
    if (clean.isEmpty || hostname.isEmpty) return;
    final config = await _readConfig();
    final names = _names(config)..[clean] = hostname;
    final current = '${config['serverAddress'] ?? ''}'.trim();
    await _writeConfig(
      current.isNotEmpty ? current : defaultHostAddress,
      _savedEntries(config),
      names,
    );
  }

  @override
  Future<WakeInfo?> fetchWakeInfo(String address) async {
    final clean = address.trim();
    if (clean.isEmpty) return null;
    final map = await restGetJson(
      clean,
      '/api/wake/info',
      timeout: const Duration(seconds: 5),
    );
    if (map == null) return null;
    final info = WakeInfo.fromJson(map);
    return info.ok ? info : null;
  }

  @override
  Future<SavedServer?> syncServerWakeInfo(String address) async {
    final clean = address.trim();
    if (clean.isEmpty) return null;
    final info = await fetchWakeInfo(clean);
    if (info == null) return null;
    final nic = pickBestWakeNic(info, clean);
    if (nic == null && info.platform.isEmpty) return null;

    final config = await _readConfig();
    final entries = _savedEntries(config);
    final current = '${config['serverAddress'] ?? ''}'.trim();
    final normalizedClean = normalizeBaseUrl(clean);

    // Khớp địa chỉ đã lưu (kể cả trường hợp có/không có `http://`) để không tạo mục trùng.
    var targetAddress = clean;
    for (final entry in entries) {
      if (entry.address == clean ||
          normalizeBaseUrl(entry.address) == normalizedClean) {
        targetAddress = entry.address;
        break;
      }
    }
    if (targetAddress == clean &&
        current.isNotEmpty &&
        normalizeBaseUrl(current) == normalizedClean) {
      targetAddress = current;
    }

    final updatedList = updateSavedServerWakeInfo(
      entries,
      targetAddress,
      mac: nic?.mac,
      broadcast: nic?.broadcast,
      wolHint: nic?.wolHint,
      platform: info.platform,
      nicName: nic?.name,
      insertIfMissing: true,
    );
    await _writeConfig(
      current.isNotEmpty ? current : targetAddress,
      updatedList,
      _names(config),
    );
    for (final entry in updatedList) {
      if (entry.address == targetAddress) return entry;
    }
    return null;
  }

  @override
  Future<WakeSendResult> wakeServer(
    SavedServer target, {
    String? currentConnectedAddress,
  }) async {
    final mac = (target.mac ?? '').trim();
    if (mac.isEmpty) {
      return const WakeSendResult(
        ok: false,
        path: WakeSendPath.unavailable,
        errorMessage: kWakeMissingMacMessage,
      );
    }
    final packet = buildWolMagicPacket(mac);
    if (packet == null) {
      return const WakeSendResult(
        ok: false,
        path: WakeSendPath.unavailable,
        errorMessage: 'Địa chỉ MAC không hợp lệ để gửi Wake-on-LAN',
      );
    }

    // Đường 1: gửi qua một máy chủ muop-agent khác đang kết nối cùng LAN (`POST /api/wake`).
    final relay =
        (currentConnectedAddress ??
                _lastConnectAddress ??
                _gateway.connectedBaseUrl)
            .trim();
    if (isSocketConnected &&
        relay.isNotEmpty &&
        normalizeBaseUrl(relay) != normalizeBaseUrl(target.address)) {
      try {
        final body = <String, dynamic>{
          'mac': mac,
          if (target.broadcast != null && target.broadcast!.trim().isNotEmpty)
            'broadcast': target.broadcast!.trim(),
        };
        final (status, decoded) = await restRequest(
          relay,
          'POST',
          '/api/wake',
          body: body,
          timeout: const Duration(seconds: 5),
        );
        if (status == 200 && decoded['ok'] == true) {
          return WakeSendResult(
            ok: true,
            path: WakeSendPath.relayServer,
            relayAddress: relay,
          );
        }
      } catch (_) {
        // Nếu máy chủ trung gian lỗi thì thử tiếp đường UDP trực tiếp (native) hoặc báo lỗi (web).
      }
    }

    // Đường 2: trên app native gửi UDP broadcast trực tiếp (`RawDatagramSocket`).
    if (_wolSender.isSupported) {
      try {
        await _wolSender.sendMagicPacket(
          packet: packet,
          broadcastAddress: target.broadcast,
        );
        return const WakeSendResult(ok: true, path: WakeSendPath.directUdp);
      } catch (e) {
        return WakeSendResult(
          ok: false,
          path: WakeSendPath.directUdp,
          errorMessage: 'Không gửi được tín hiệu đánh thức qua mạng LAN: $e',
        );
      }
    }

    // Đường 3: trên web không có máy chủ trung gian cùng LAN.
    return const WakeSendResult(
      ok: false,
      path: WakeSendPath.unavailable,
      errorMessage: kWakeNeedRelayOnWebMessage,
    );
  }

  /// Quét mạng LAN của máy client: thăm `/api/ping` cổng 8787 trên mọi IP của các dải /24
  /// (song song, tối đa [_scanConcurrency] kết nối cùng lúc).
  @override
  Future<List<LanServer>> scanLanServers({
    void Function(int done, int total)? onProgress,
  }) async {
    // Trình duyệt không liệt kê được giao diện mạng: web không quét LAN
    if (kIsWeb) return const [];
    final locals = <String>[];
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in interfaces) {
        if (isVirtualInterfaceName(iface.name)) continue;
        for (final addr in iface.addresses) {
          locals.add(addr.address);
        }
      }
    } catch (_) {}
    final hosts = lanHostsFor(locals);
    final total = hosts.length;
    final found = <LanServer>[];
    var next = 0;
    var done = 0;

    Future<void> worker() async {
      while (next < hosts.length) {
        final ip = hosts[next++];
        final server = await _probeLanServer(ip);
        if (server != null) found.add(server);
        done++;
        onProgress?.call(done, total);
      }
    }

    await Future.wait([
      for (var i = 0; i < _scanConcurrency; i++) worker(),
    ]);
    return sortByIp(found);
  }

  static const int _scanConcurrency = 48;
  static const Duration _scanTimeout = Duration(milliseconds: 700);

  /// Thăm `http://<ip>:8787/api/ping`; trả về server nếu đúng là muop-agent
  Future<LanServer?> _probeLanServer(String ip) async {
    try {
      final uri = Uri.parse('http://$ip:$defaultServerPort/api/ping');
      final reply = await httpRequest('GET', uri, timeout: _scanTimeout);
      if (reply.status != 200) return null;
      final decoded = jsonDecode(reply.text);
      if (decoded is! Map || !isMuopServerPing(decoded)) return null;
      return LanServer(
        ip: ip,
        hostname: '${decoded['hostname'] ?? ''}',
        engine: '${decoded['engine'] ?? ''}',
      );
    } catch (_) {
      return null;
    }
  }

  /// Kiểm tra kết nối tới Rust Server qua HTTP `/api/ping`
  @override
  Future<RemotePingResult> pingRemoteServer(String address) async {
    final baseUrl = normalizeBaseUrl(address);
    final sw = Stopwatch()..start();
    try {
      final uri = Uri.parse('$baseUrl/api/ping');
      final reply = await httpRequest(
        'GET',
        uri,
        timeout: const Duration(seconds: 4),
      );
      sw.stop();
      if (reply.status == 200) {
        final map = jsonDecode(reply.text) as Map<String, dynamic>;
        final ips = <String>[];
        if (map['ips'] is List) {
          for (final item in map['ips'] as List) {
            ips.add('$item');
          }
        }
        return RemotePingResult(
          isOnline: true,
          latencyMs: sw.elapsedMilliseconds,
          hostname: '${map['hostname'] ?? 'Linux PC'}',
          engine: '${map['engine'] ?? 'rust-axum-socketio'}',
          lanIps: ips,
        );
      }
      return RemotePingResult(
        isOnline: false,
        latencyMs: sw.elapsedMilliseconds,
        errorMessage: 'HTTP ${reply.status}',
      );
    } catch (e) {
      sw.stop();
      return RemotePingResult(
        isOnline: false,
        latencyMs: sw.elapsedMilliseconds,
        errorMessage: '$e',
      );
    }
  }

  @override
  void connectSocket(String address, {bool forceNew = false}) {
    final trimmed = address.trim();
    if (trimmed.isNotEmpty) {
      _lastConnectAddress = trimmed;
    }
    _gateway.connect(normalizeBaseUrl(address), forceNew: forceNew);
  }

  @override
  void disconnectSocket() => _gateway.disconnect();

  @override
  bool get isSocketConnected => _gateway.connected;

  @override
  Stream<bool> get socketConnectionStream => _gateway.statusStream;
}
