import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/outgoing_message.dart';

/// Mã bản nháp riêng cho mỗi lần mở khung chat mới (thay khóa chung `pending_optimistic`).
String newDraftId() => 'draft-${newOutgoingId()}';

/// Tin đầu của một phiên chat mới đang chờ xác nhận hoặc chờ `conversationId`/`rootId`.
///
/// Chọn room CHỈ dựa trên [clientMessageId] và ID room do máy chủ trả về; tuyệt đối không đoán
/// room qua nội dung prompt hay danh sách conversation cũ.
class PendingNewConversation {
  const PendingNewConversation({
    required this.draftId,
    required this.clientMessageId,
    required this.createdAt,
    this.serverAddress = '',
    this.projectPath = '',
    this.model = '',
    this.agentName = '',
    this.status = ChatSendStatus.pending,
    this.conversationId = '',
    this.rootId = '',
    this.source = '',
    this.delivery = '',
    this.error = '',
  });

  final String draftId;
  final String clientMessageId;
  final DateTime createdAt;
  final String serverAddress;
  final String projectPath;
  final String model;
  final String agentName;
  final ChatSendStatus status;
  final String conversationId;
  final String rootId;
  final String source;
  final String delivery;
  final String error;

  /// Room đích ưu tiên `rootId`, dự phòng `conversationId`.
  String get effectiveRoomId => rootId.isNotEmpty ? rootId : conversationId;

  bool get hasRoomId => effectiveRoomId.isNotEmpty;

  /// Đang chờ máy chủ cấp ID room cho tin đầu.
  bool get isWaitingForRoomId => !hasRoomId && status != ChatSendStatus.failed;

  /// Cần tra cứu `GET /api/chat/message-status?clientMessageId=...`.
  bool get needsStatusLookup =>
      status == ChatSendStatus.pending ||
      status == ChatSendStatus.unknown ||
      (status == ChatSendStatus.accepted && !hasRoomId);

  /// Nhãn hiển thị ở thanh trạng thái hoặc `composer-blocked`.
  String get statusLabel {
    switch (status) {
      case ChatSendStatus.accepted:
        return hasRoomId ? '' : 'Đang xác nhận tin đầu…';
      case ChatSendStatus.pending:
        return 'Đang kiểm tra trạng thái gửi…';
      case ChatSendStatus.unknown:
        return error.isNotEmpty
            ? 'Chưa xác định được trạng thái gửi: $error'
            : 'Chưa xác định được trạng thái gửi';
      case ChatSendStatus.failed:
        return error.isNotEmpty ? 'Chưa gửi được: $error' : 'Chưa gửi được';
    }
  }

  /// Chỉ khớp đúng [clientMessageId]; không so nội dung prompt.
  bool matchesClientMessageId(String eventClientMessageId) {
    final clean = eventClientMessageId.trim();
    return clientMessageId.isNotEmpty && clean == clientMessageId;
  }

  /// Áp kết quả từ `POST /api/chat/send` hoặc `GET /api/chat/message-status` nếu đúng mã.
  ///
  /// Không hạ cấp trạng thái đã có ID room (`accepted` + `hasRoomId`) về `pending`/`unknown`/`failed`.
  PendingNewConversation applyResult(ChatSendResult result) {
    if (result.clientMessageId.isNotEmpty &&
        !matchesClientMessageId(result.clientMessageId)) {
      return this;
    }
    if (status == ChatSendStatus.accepted &&
        hasRoomId &&
        result.status != ChatSendStatus.accepted) {
      return this;
    }
    return copyWith(
      status: result.status,
      conversationId: result.conversationId.isNotEmpty
          ? result.conversationId
          : conversationId,
      rootId: result.rootId.isNotEmpty ? result.rootId : rootId,
      source: result.source.isNotEmpty ? result.source : source,
      delivery: result.delivery.isNotEmpty ? result.delivery : delivery,
      error: result.status == ChatSendStatus.accepted ? '' : result.error,
    );
  }

  PendingNewConversation copyWith({
    String? serverAddress,
    String? projectPath,
    String? model,
    String? agentName,
    ChatSendStatus? status,
    String? conversationId,
    String? rootId,
    String? source,
    String? delivery,
    String? error,
  }) {
    return PendingNewConversation(
      draftId: draftId,
      clientMessageId: clientMessageId,
      createdAt: createdAt,
      serverAddress: serverAddress ?? this.serverAddress,
      projectPath: projectPath ?? this.projectPath,
      model: model ?? this.model,
      agentName: agentName ?? this.agentName,
      status: status ?? this.status,
      conversationId: conversationId ?? this.conversationId,
      rootId: rootId ?? this.rootId,
      source: source ?? this.source,
      delivery: delivery ?? this.delivery,
      error: error ?? this.error,
    );
  }

  Map<String, dynamic> toJson() => {
    'draftId': draftId,
    'clientMessageId': clientMessageId,
    'createdAt': createdAt.toIso8601String(),
    'serverAddress': serverAddress,
    'projectPath': projectPath,
    'model': model,
    'agentName': agentName,
    'status': status.wireValue,
    'conversationId': conversationId,
    'rootId': rootId,
    'source': source,
    'delivery': delivery,
    'error': error,
  };

  factory PendingNewConversation.fromJson(Map<String, dynamic> json) {
    final convId = '${json['conversationId'] ?? ''}'.trim();
    final rootId = '${json['rootId'] ?? ''}'.trim();
    final status = ChatSendStatus.fromWire(
      json['status'],
      ok: convId.isNotEmpty || rootId.isNotEmpty,
      fallbackUnknown: true,
    );
    return PendingNewConversation(
      draftId: '${json['draftId'] ?? ''}'.trim(),
      clientMessageId: '${json['clientMessageId'] ?? ''}'.trim(),
      createdAt:
          DateTime.tryParse('${json['createdAt'] ?? ''}') ?? DateTime.now(),
      serverAddress: '${json['serverAddress'] ?? ''}',
      projectPath: '${json['projectPath'] ?? ''}',
      model: '${json['model'] ?? ''}',
      agentName: '${json['agentName'] ?? ''}',
      status: status,
      conversationId: convId,
      rootId: rootId,
      source: '${json['source'] ?? ''}'.trim(),
      delivery: '${json['delivery'] ?? ''}'.trim(),
      error: '${json['error'] ?? ''}',
    );
  }
}

/// Cập nhật [pending] từ [result] chỉ khi khớp đúng `clientMessageId`.
PendingNewConversation? resolvePendingNewConversation({
  required PendingNewConversation? pending,
  required ChatSendResult result,
}) {
  if (pending == null) return null;
  return pending.applyResult(result);
}
