/// Danh sách server đã kết nối trước đây (mới nhất đứng đầu), kèm thông tin Wake-on-LAN.
/// Thuần Dart, không phụ thuộc IO.
library;

const int kMaxSavedServers = 10;

/// Thông tin một card mạng (NIC) thật trả về từ `GET /api/wake/info`.
class WakeNicInfo {
  const WakeNicInfo({
    required this.name,
    required this.mac,
    required this.ip,
    required this.broadcast,
    required this.wolHint,
  });

  final String name;
  final String mac;
  final String ip;
  final String broadcast;

  /// `'enabled'` | `'disabled'` | `'unknown'`
  final String wolHint;

  factory WakeNicInfo.fromJson(Map<String, dynamic> json) => WakeNicInfo(
    name: '${json['name'] ?? ''}'.trim(),
    mac: '${json['mac'] ?? ''}'.trim().toLowerCase(),
    ip: '${json['ip'] ?? ''}'.trim(),
    broadcast: '${json['broadcast'] ?? ''}'.trim(),
    wolHint: '${json['wolHint'] ?? 'unknown'}'.trim().toLowerCase(),
  );

  Map<String, dynamic> toJson() => {
    'name': name,
    'mac': mac,
    'ip': ip,
    'broadcast': broadcast,
    'wolHint': wolHint,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WakeNicInfo &&
          other.name == name &&
          other.mac == mac &&
          other.ip == ip &&
          other.broadcast == broadcast &&
          other.wolHint == wolHint;

  @override
  int get hashCode => Object.hash(name, mac, ip, broadcast, wolHint);
}

/// Phản hồi của `GET /api/wake/info`.
class WakeInfo {
  const WakeInfo({
    required this.ok,
    required this.platform,
    required this.hostname,
    required this.nics,
    this.error = '',
  });

  final bool ok;

  /// `'linux'` | `'macos'` | `'other'`
  final String platform;
  final String hostname;
  final List<WakeNicInfo> nics;
  final String error;

  factory WakeInfo.fromJson(Map<String, dynamic> json) {
    final rawNics = json['nics'];
    final nics = <WakeNicInfo>[];
    if (rawNics is List) {
      for (final item in rawNics) {
        if (item is Map) {
          nics.add(WakeNicInfo.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return WakeInfo(
      ok: json['ok'] == true,
      platform: '${json['platform'] ?? ''}'.trim().toLowerCase(),
      hostname: '${json['hostname'] ?? ''}'.trim(),
      nics: List.unmodifiable(nics),
      error: '${json['error'] ?? ''}'.trim(),
    );
  }
}

/// Một máy chủ đã lưu cùng thông tin Wake-on-LAN (MAC, broadcast, gợi ý WoL).
/// Bất biến (immutable), thuần Dart.
class SavedServer {
  const SavedServer({
    required this.address,
    this.mac,
    this.broadcast,
    this.wolHint,
    this.platform,
    this.nicName,
  });

  final String address;
  final String? mac;
  final String? broadcast;

  /// `'enabled'` | `'disabled'` | `'unknown'`
  final String? wolHint;

  /// `'linux'` | `'macos'` | `'other'`
  final String? platform;
  final String? nicName;

  bool get hasMac => (mac ?? '').trim().isNotEmpty;

  bool get needsWolChecklist => wolHint == 'disabled' || wolHint == 'unknown';

  SavedServer copyWith({
    String? address,
    String? mac,
    String? broadcast,
    String? wolHint,
    String? platform,
    String? nicName,
    bool clearMac = false,
    bool clearBroadcast = false,
    bool clearWolHint = false,
    bool clearPlatform = false,
    bool clearNicName = false,
  }) => SavedServer(
    address: address != null ? address.trim() : this.address,
    mac: clearMac ? null : (mac != null ? _cleanOpt(mac) : this.mac),
    broadcast: clearBroadcast
        ? null
        : (broadcast != null ? _cleanOpt(broadcast) : this.broadcast),
    wolHint: clearWolHint
        ? null
        : (wolHint != null ? _cleanOpt(wolHint)?.toLowerCase() : this.wolHint),
    platform: clearPlatform
        ? null
        : (platform != null
              ? _cleanOpt(platform)?.toLowerCase()
              : this.platform),
    nicName: clearNicName
        ? null
        : (nicName != null ? _cleanOpt(nicName) : this.nicName),
  );

  Map<String, dynamic> toJson() => {
    'address': address,
    if (mac != null && mac!.isNotEmpty) 'mac': mac,
    if (broadcast != null && broadcast!.isNotEmpty) 'broadcast': broadcast,
    if (wolHint != null && wolHint!.isNotEmpty) 'wolHint': wolHint,
    if (platform != null && platform!.isNotEmpty) 'platform': platform,
    if (nicName != null && nicName!.isNotEmpty) 'nicName': nicName,
  };

  /// Parse từ định dạng mới (`Map`) hoặc dữ liệu cũ (`String` địa chỉ).
  /// Trả về `null` nếu thiếu địa chỉ hợp lệ.
  static SavedServer? fromJson(dynamic raw) {
    if (raw is SavedServer) {
      final addr = raw.address.trim();
      return addr.isEmpty ? null : raw.copyWith(address: addr);
    }
    if (raw is String) {
      final addr = raw.trim();
      if (addr.isEmpty) return null;
      return SavedServer(address: addr);
    }
    if (raw is Map) {
      final addr = '${raw['address'] ?? ''}'.trim();
      if (addr.isEmpty) return null;
      return SavedServer(
        address: addr,
        mac: _cleanOpt(raw['mac'])?.toLowerCase(),
        broadcast: _cleanOpt(raw['broadcast']),
        wolHint: _cleanOpt(raw['wolHint'])?.toLowerCase(),
        platform: _cleanOpt(raw['platform'])?.toLowerCase(),
        nicName: _cleanOpt(raw['nicName']),
      );
    }
    return null;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SavedServer &&
          other.address == address &&
          other.mac == mac &&
          other.broadcast == broadcast &&
          other.wolHint == wolHint &&
          other.platform == platform &&
          other.nicName == nicName;

  @override
  int get hashCode =>
      Object.hash(address, mac, broadcast, wolHint, platform, nicName);

  @override
  String toString() =>
      'SavedServer(address: $address, mac: $mac, broadcast: $broadcast, wolHint: $wolHint, platform: $platform)';
}

String? _cleanOpt(dynamic value) {
  if (value == null) return null;
  final s = '$value'.trim();
  return s.isEmpty ? null : s;
}

/// Di chuyển (migrate) danh sách máy đã lưu từ định dạng cũ (`List<String>`) hoặc
/// định dạng mới (`List<Map>`) / trộn lẫn sang `List<SavedServer>` không mất địa chỉ.
/// Bỏ trùng theo `address` (giữ vị trí đầu tiên và gộp thông tin MAC/broadcast nếu bản đầu thiếu)
/// và giới hạn tối đa [kMaxSavedServers] mục.
List<SavedServer> migrateSavedServers(dynamic rawList) {
  if (rawList is! List) return const [];
  final out = <SavedServer>[];
  final indexByAddr = <String, int>{};
  for (final item in rawList) {
    final parsed = SavedServer.fromJson(item);
    if (parsed == null) continue;
    final existingIdx = indexByAddr[parsed.address];
    if (existingIdx != null) {
      final prev = out[existingIdx];
      out[existingIdx] = prev.copyWith(
        mac: prev.mac ?? parsed.mac,
        broadcast: prev.broadcast ?? parsed.broadcast,
        wolHint: prev.wolHint ?? parsed.wolHint,
        platform: prev.platform ?? parsed.platform,
        nicName: prev.nicName ?? parsed.nicName,
      );
      continue;
    }
    if (out.length >= kMaxSavedServers) continue;
    indexByAddr[parsed.address] = out.length;
    out.add(parsed);
  }
  return out;
}

/// Đưa [address] lên đầu danh sách (bỏ trùng theo `address`, giữ nguyên MAC/broadcast cũ nếu
/// không truyền mới, giới hạn tối đa [kMaxSavedServers] mục).
List<SavedServer> rememberServer(
  List<SavedServer> servers,
  String address, {
  String? mac,
  String? broadcast,
  String? wolHint,
  String? platform,
  String? nicName,
}) {
  final clean = address.trim();
  if (clean.isEmpty) return List<SavedServer>.of(servers);
  SavedServer? existing;
  for (final item in servers) {
    if (item.address == clean) {
      existing = item;
      break;
    }
  }
  final updated = (existing ?? SavedServer(address: clean)).copyWith(
    address: clean,
    mac: _cleanOpt(mac)?.toLowerCase(),
    broadcast: _cleanOpt(broadcast),
    wolHint: _cleanOpt(wolHint)?.toLowerCase(),
    platform: _cleanOpt(platform)?.toLowerCase(),
    nicName: _cleanOpt(nicName),
  );
  return [
    updated,
    ...servers.where((s) => s.address != clean),
  ].take(kMaxSavedServers).toList();
}

/// Cập nhật thông tin Wake-on-LAN của một máy đã lưu theo [address] mà không đổi thứ tự danh sách.
/// Nếu chưa có trong danh sách thì giữ nguyên danh sách (trừ khi [insertIfMissing] là `true`).
List<SavedServer> updateSavedServerWakeInfo(
  List<SavedServer> servers,
  String address, {
  String? mac,
  String? broadcast,
  String? wolHint,
  String? platform,
  String? nicName,
  bool insertIfMissing = false,
}) {
  final clean = address.trim();
  if (clean.isEmpty) return List<SavedServer>.of(servers);
  var found = false;
  final out = <SavedServer>[];
  for (final item in servers) {
    if (item.address == clean) {
      found = true;
      out.add(
        item.copyWith(
          mac: _cleanOpt(mac)?.toLowerCase(),
          broadcast: _cleanOpt(broadcast),
          wolHint: _cleanOpt(wolHint)?.toLowerCase(),
          platform: _cleanOpt(platform)?.toLowerCase(),
          nicName: _cleanOpt(nicName),
        ),
      );
    } else {
      out.add(item);
    }
  }
  if (!found && insertIfMissing) {
    return rememberServer(
      out,
      clean,
      mac: mac,
      broadcast: broadcast,
      wolHint: wolHint,
      platform: platform,
      nicName: nicName,
    );
  }
  return out;
}

/// Bỏ [address] khỏi danh sách theo `address`.
List<SavedServer> forgetServer(List<SavedServer> servers, String address) {
  final clean = address.trim();
  return servers.where((s) => s.address != clean).toList();
}

/// Trích host từ địa chỉ server (`192.168.1.50:8787`, `http://192.168.1.50:8787`, `localhost`).
String extractServerHost(String address) {
  final trimmed = address.trim();
  if (trimmed.isEmpty) return '';
  final withScheme =
      trimmed.startsWith('http://') || trimmed.startsWith('https://')
      ? trimmed
      : 'http://$trimmed';
  return (Uri.tryParse(withScheme)?.host ?? '').trim().toLowerCase();
}

/// Chọn NIC phù hợp nhất từ kết quả `GET /api/wake/info`:
/// 1. Ưu tiên NIC có IP khớp địa chỉ server.
/// 2. Nếu không khớp IP, chọn NIC đầu tiên có `wolHint != 'disabled'`.
WakeNicInfo? pickBestWakeNic(WakeInfo info, String serverAddress) {
  if (!info.ok || info.nics.isEmpty) return null;
  final host = extractServerHost(serverAddress);
  if (host.isNotEmpty) {
    for (final nic in info.nics) {
      if (nic.mac.isNotEmpty && nic.ip.trim().toLowerCase() == host) {
        return nic;
      }
    }
  }
  for (final nic in info.nics) {
    if (nic.mac.isNotEmpty && nic.wolHint != 'disabled') {
      return nic;
    }
  }
  return null;
}

/// Phân tích địa chỉ MAC 6 byte hex (`:` hoặc `-`, không trộn lẫn, loại bỏ toàn 0 / toàn FF).
List<int>? parseWolMacBytes(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final hasColon = trimmed.contains(':');
  final hasDash = trimmed.contains('-');
  if (hasColon == hasDash) return null;
  final parts = trimmed.split(hasColon ? ':' : '-');
  if (parts.length != 6) return null;
  final bytes = <int>[];
  for (final part in parts) {
    if (part.length != 2) return null;
    final val = int.tryParse(part, radix: 16);
    if (val == null || val < 0 || val > 255) return null;
    bytes.add(val);
  }
  final allZero = bytes.every((b) => b == 0);
  final allFf = bytes.every((b) => b == 0xff);
  if (allZero || allFf) return null;
  return bytes;
}

/// Dựng Wake-on-LAN magic packet 102 byte: 6 byte `0xFF` + 16 lần lặp MAC 6 byte.
List<int>? buildWolMagicPacket(String mac) {
  final bytes = parseWolMacBytes(mac);
  if (bytes == null) return null;
  final packet = List<int>.filled(102, 0);
  for (var i = 0; i < 6; i++) {
    packet[i] = 0xff;
  }
  for (var rep = 0; rep < 16; rep++) {
    final offset = 6 + rep * 6;
    for (var i = 0; i < 6; i++) {
      packet[offset + i] = bytes[i];
    }
  }
  return packet;
}
