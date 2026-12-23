import 'package:muop_agent/features/bridge/domain/bridge_entities.dart';
import 'package:muop_agent/features/interactions/domain/interaction_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';

/// Interface (domain) của feature bridge. Presentation chỉ phụ thuộc interface này.
/// Mọi lời gọi đi tới server đang kết nối (`address`), server đó chuyển tiếp tới máy A.
abstract class BridgeRepository {
  Future<BridgeStatus> fetchStatus(String address);

  /// Đặt địa chỉ máy A và kết nối lại. `url` rỗng = ngắt kết nối.
  Future<BridgeStatus> setPeer(String address, {required String url});

  /// Gửi lượt chat tới agent trên máy A. `conversationId` rỗng = conversation mới.
  /// `images` là ảnh đính kèm dạng JSON của chat (`name`, `mimeType`, `dataBase64`).
  Future<BridgeSendResult> sendPrompt(
    String address, {
    required String prompt,
    required String projectPath,
    String conversationId = '',
    String model = '',
    List<Map<String, dynamic>> images = const [],
  });

  /// Gọi model trên máy A để tiếp tục thực thi một conversation đang có trên máy đang kết nối.
  /// Máy chủ tự đóng gói ngữ cảnh ở lần đầu và nối tiếp ở các lượt sau.
  Future<BridgeSendResult> continueConversation(
    String address, {
    required String conversationId,
    required String prompt,
    required String projectPath,
    required String model,
    String agentName = '',
    List<Map<String, dynamic>> images = const [],
  });

  /// Tên máy A và danh sách model của máy A
  Future<PeerMeta> fetchPeerMeta(String address);

  /// Danh sách conversation trên máy A (dạng summary, như `sessions:list`)
  Future<List<Map<String, dynamic>>> fetchPeerSessions(String address);

  /// Chi tiết một conversation trên máy A (đầy đủ steps). Null nếu không lấy được.
  Future<Map<String, dynamic>?> fetchPeerSession(
    String address, {
    required String id,
  });

  /// Quota của máy phụ (`agy`, `claude` hoặc `codex`). Null khi không kết nối được máy phụ.
  Future<QuotaReport?> fetchPeerQuota(
    String address, {
    required String provider,
  });

  Future<BridgeSendResult> stopTurn(
    String address, {
    required String conversationId,
  });

  /// Tương tác Claude đang chờ phản hồi trên máy A. `interaction` null = không có việc chờ.
  Future<({PendingClaudeInteraction? interaction, String error})>
  fetchPendingInteraction(String address, {required String conversationId});

  /// Trả lời câu hỏi hoặc duyệt/góp ý kế hoạch của Claude trên máy A.
  /// Trả về null nếu thành công, ngược lại là thông báo lỗi.
  Future<String?> respondInteraction(
    String address, {
    required String conversationId,
    required String toolUseId,
    required String projectPath,
    required String model,
    required String decision,
    List<Map<String, String>> answers = const [],
    String feedback = '',
  });

  /// Sự kiện do server chuyển tiếp từ máy A (`bridge:*`), theo server đang kết nối
  Stream<BridgeEvent> watchEvents();
}

/// Kênh đăng ký room `bridge-peer:<id>` cho conversation máy phụ chưa liên kết.
/// Tách thành interface riêng để không phá các lớp fake chỉ kiểm thử [BridgeRepository] cơ bản.
abstract class BridgePeerWatchTransport {
  /// Gửi `bridge:watch` có ACK để vào room `bridge-peer:<conversationId>`.
  Future<BridgeWatchAck?> watchPeerConversation(
    String conversationId, {
    String? cursor,
    Duration timeout = const Duration(seconds: 10),
  });

  /// Gửi `bridge:unwatch` để rời room `bridge-peer:*` hiện tại trên socket.
  void unwatchPeerConversation();

  /// Gói delta `bridge:conversation:update` trong room đã watch.
  Stream<Map<String, dynamic>> get peerConversationUpdateStream;

  /// Gói stream `bridge:conversation:stream` trong room đã watch.
  Stream<Map<String, dynamic>> get peerConversationStreamEvents;

  /// Thông báo `bridge:conversation:resync` khi máy phụ có thay đổi cần đối soát lại.
  Stream<BridgeConversationNotice> get peerConversationResyncStream;

  /// Thông báo `bridge:conversation:gone` khi hội thoại máy phụ không còn tồn tại / mất quyền.
  Stream<BridgeConversationNotice> get peerConversationGoneStream;
}
