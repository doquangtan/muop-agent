import 'dart:async';

import 'package:muop_agent/features/connection/domain/connection_entities.dart';
import 'package:muop_agent/features/connection/domain/lan_scan.dart';
import 'package:muop_agent/features/connection/domain/saved_servers.dart';

/// Thông báo khi máy đã lưu chưa có địa chỉ MAC để đánh thức.
const String kWakeMissingMacMessage =
    'Chưa biết địa chỉ MAC, hãy kết nối máy này một lần khi nó đang bật';

/// Thông báo trên web khi không có máy chủ muop-agent khác cùng LAN để gửi hộ.
const String kWakeNeedRelayOnWebMessage =
    'Cần một máy chủ muop-agent khác trong cùng mạng để đánh thức';

/// Đường gửi tín hiệu đánh thức Wake-on-LAN.
enum WakeSendPath { relayServer, directUdp, unavailable }

/// Kết quả một lần gửi tín hiệu đánh thức Wake-on-LAN.
class WakeSendResult {
  const WakeSendResult({
    required this.ok,
    required this.path,
    this.relayAddress,
    this.errorMessage = '',
  });

  final bool ok;
  final WakeSendPath path;
  final String? relayAddress;
  final String errorMessage;
}

/// Interface gửi Wake-on-LAN magic packet trực tiếp qua UDP broadcast.
/// Bản native dùng `RawDatagramSocket`; bản web dùng stub trả về không hỗ trợ.
abstract class DirectWolSender {
  bool get isSupported;

  Future<void> sendMagicPacket({
    required List<int> packet,
    String? broadcastAddress,
    List<int> ports = const [9, 7],
  });
}

/// Stub cho nền tảng không hỗ trợ UDP raw socket (ví dụ trình duyệt Web).
class StubDirectWolSender implements DirectWolSender {
  const StubDirectWolSender();

  @override
  bool get isSupported => false;

  @override
  Future<void> sendMagicPacket({
    required List<int> packet,
    String? broadcastAddress,
    List<int> ports = const [9, 7],
  }) {
    return Future<void>.error(
      UnsupportedError(kWakeNeedRelayOnWebMessage),
    );
  }
}

/// Interface (domain) của feature connection. Presentation chỉ phụ thuộc interface này.
abstract class ConnectionRepository {
  Future<String> loadSavedServerAddress();

  /// Ghi nhận địa chỉ đang dùng (đưa lên đầu danh sách đã lưu)
  Future<void> saveServerAddress(String address);

  /// Các server đã kết nối trước đây (chỉ địa chỉ), mới nhất đứng đầu
  Future<List<String>> loadSavedServers();

  /// Xóa một server khỏi danh sách đã lưu (kể cả tên đã nhớ)
  Future<void> removeSavedServer(String address);

  /// Tên máy (hostname) đã nhớ theo địa chỉ, lấy từ lần kết nối/kiểm tra thành công
  Future<Map<String, String>> loadServerNames();

  /// Ghi tên máy cho một địa chỉ đã lưu
  Future<void> saveServerName(String address, String name);

  Future<RemotePingResult> pingRemoteServer(String address);

  /// Quét các dải /24 của mạng LAN (cổng mặc định 8787) tìm máy chủ muop-agent.
  /// [onProgress] báo số IP đã thăm / tổng số IP.
  Future<List<LanServer>> scanLanServers({
    void Function(int done, int total)? onProgress,
  });

  void connectSocket(String address, {bool forceNew = false});

  void disconnectSocket();

  bool get isSocketConnected;

  Stream<bool> get socketConnectionStream;
}

/// Phần mở rộng của [ConnectionRepository] cho danh sách máy kèm MAC/broadcast và đánh thức WoL.
/// Tách riêng để tương thích hoàn toàn với các fake repository cũ chỉ implement [ConnectionRepository].
abstract class WakeServerRepository {
  /// Danh sách máy đã lưu đầy đủ (`address`, `mac`, `broadcast`, `wolHint`, `platform`).
  Future<List<SavedServer>> loadSavedServerEntries();

  /// Gọi `GET /api/wake/info` tới [address].
  Future<WakeInfo?> fetchWakeInfo(String address);

  /// Gọi `GET /api/wake/info` và lưu MAC/broadcast/wolHint của NIC phù hợp nhất vào cấu hình.
  Future<SavedServer?> syncServerWakeInfo(String address);

  /// Gửi magic packet đánh thức [target]:
  /// 1. Qua máy chủ muop-agent khác đang kết nối cùng LAN (`POST /api/wake`).
  /// 2. Trên app native: gửi UDP broadcast trực tiếp (`RawDatagramSocket`).
  /// 3. Trên web không có máy chủ trung gian: trả lỗi [kWakeNeedRelayOnWebMessage].
  Future<WakeSendResult> wakeServer(
    SavedServer target, {
    String? currentConnectedAddress,
  });
}

/// Tiện ích gọi các thao tác WoL từ bất kỳ [ConnectionRepository] nào.
extension ConnectionRepositoryWakeExt on ConnectionRepository {
  Future<List<SavedServer>> loadSavedServerEntries() async {
    if (this case final WakeServerRepository repo) {
      return repo.loadSavedServerEntries();
    }
    final legacy = await loadSavedServers();
    return [for (final addr in legacy) SavedServer(address: addr)];
  }

  Future<WakeInfo?> fetchWakeInfo(String address) async {
    if (this case final WakeServerRepository repo) {
      return repo.fetchWakeInfo(address);
    }
    return null;
  }

  Future<SavedServer?> syncServerWakeInfo(String address) async {
    if (this case final WakeServerRepository repo) {
      return repo.syncServerWakeInfo(address);
    }
    return null;
  }

  Future<WakeSendResult> wakeServer(
    SavedServer target, {
    String? currentConnectedAddress,
  }) async {
    if (this case final WakeServerRepository repo) {
      return repo.wakeServer(
        target,
        currentConnectedAddress: currentConnectedAddress,
      );
    }
    return const WakeSendResult(
      ok: false,
      path: WakeSendPath.unavailable,
      errorMessage: kWakeNeedRelayOnWebMessage,
    );
  }
}
