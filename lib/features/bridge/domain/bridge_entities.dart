import 'package:muop_agent/features/chat/domain/chat_entities.dart';

/// Trạng thái cầu nối của server đang kết nối tới máy A (`GET /api/bridge/status`)
class BridgeStatus {
  const BridgeStatus({
    required this.url,
    required this.connected,
    required this.error,
    this.ok = true,
    this.registered = false,
    this.registerError = '',
  });

  /// Địa chỉ máy A đã lưu trên server (rỗng nếu chưa cấu hình)
  final String url;
  final bool connected;

  /// Lỗi của lần kết nối gần nhất (rỗng khi đang kết nối tốt)
  final String error;

  /// false khi server từ chối yêu cầu (ví dụ địa chỉ sai); `error` ghi lý do
  final bool ok;

  /// Máy phụ đã đăng ký máy này khi được thêm vào cầu nối (chỉ có sau `POST /api/bridge/peer`)
  final bool registered;

  /// Lý do máy phụ không đăng ký được (ví dụ thiếu FUSE, không kết nối được tới máy này)
  final String registerError;

  bool get configured => url.isNotEmpty;

  factory BridgeStatus.fromJson(Map<String, dynamic> json) => BridgeStatus(
    url: (json['url'] ?? '') as String,
    connected: json['connected'] == true,
    error: (json['error'] ?? '') as String,
    ok: json['ok'] != false,
    registered: json['registered'] == true,
    registerError: (json['registerError'] ?? '') as String,
  );

  factory BridgeStatus.failure(String error) =>
      BridgeStatus(url: '', connected: false, error: error, ok: false);
}

/// Kết quả gửi lượt chat tới máy A (ack của `chat:send` trên A)
class BridgeSendResult {
  const BridgeSendResult({
    required this.ok,
    required this.error,
    this.conversationId = '',
    this.rootId = '',
    this.clientMessageId = '',
    this.source = '',
    this.delivery = '',
    this.status,
  });

  final bool ok;
  final String error;
  final String conversationId;
  final String rootId;
  final String clientMessageId;

  /// `claude-cli`, `agy` hoặc `codex`, do máy A trả về
  final String source;
  final String delivery;
  final ChatSendStatus? status;

  ChatSendStatus get effectiveStatus =>
      status ?? (ok ? ChatSendStatus.accepted : ChatSendStatus.failed);

  ChatSendResult toChatSendResult({
    required String projectPath,
    String fallbackConversationId = '',
    String fallbackClientMessageId = '',
  }) {
    final cid = conversationId.isNotEmpty
        ? conversationId
        : fallbackConversationId;
    final rid = rootId.isNotEmpty ? rootId : cid;
    final cmid = clientMessageId.isNotEmpty
        ? clientMessageId
        : fallbackClientMessageId;
    return ChatSendResult(
      ok: ok,
      conversationId: cid,
      rootId: rid,
      clientMessageId: cmid,
      projectPath: projectPath,
      source: source,
      delivery: delivery,
      status: effectiveStatus,
      error: error,
    );
  }

  factory BridgeSendResult.fromJson(Map<String, dynamic> json) {
    final ok = json['ok'] == true;
    return BridgeSendResult(
      ok: ok,
      error: '${json['error'] ?? ''}',
      conversationId: '${json['conversationId'] ?? ''}'.trim(),
      rootId: '${json['rootId'] ?? ''}'.trim(),
      clientMessageId: '${json['clientMessageId'] ?? ''}'.trim(),
      source: '${json['source'] ?? ''}'.trim(),
      delivery: '${json['delivery'] ?? ''}'.trim(),
      status: ChatSendStatus.fromWire(json['status'], ok: ok),
    );
  }

  factory BridgeSendResult.failure(
    String error, {
    ChatSendStatus status = ChatSendStatus.failed,
  }) => BridgeSendResult(ok: false, error: error, status: status);
}

/// Thông tin máy A lấy qua cầu nối (`GET /api/bridge/meta` → `/api/meta` của A):
/// tên máy và danh sách model để thêm vào màn chat.
class PeerMeta {
  const PeerMeta({
    required this.ok,
    required this.hostname,
    required this.models,
    required this.labels,
    this.contextLimits = const {},
    required this.error,
  });

  final bool ok;
  final String hostname;
  final List<String> models;
  final Map<String, String> labels;

  /// Giới hạn context theo model id của máy phụ (`modelContextLimits` của máy phụ)
  final Map<String, int> contextLimits;
  final String error;

  factory PeerMeta.fromJson(Map<String, dynamic> json) {
    final rawModels = json['availableModels'];
    final rawLabels = json['modelLabels'];
    final models = rawModels is List
        ? rawModels.map((e) => '$e').where((e) => e.isNotEmpty).toList()
        : <String>[];
    final labels = <String, String>{};
    if (rawLabels is Map) {
      rawLabels.forEach((k, v) => labels['$k'] = '$v');
    }
    // Lỗi từ server (ok=false) hoặc máy A chưa có model: báo lý do thay vì danh sách rỗng im lặng
    final String error;
    if (json['ok'] == false) {
      error = '${json['error'] ?? 'Không lấy được thông tin máy phụ'}';
    } else if (models.isEmpty) {
      error = 'Máy phụ chưa có model nào';
    } else {
      error = '';
    }
    final limits = <String, int>{};
    final rawLimits = json['modelContextLimits'];
    if (rawLimits is Map) {
      rawLimits.forEach((k, v) {
        final n = v is num ? v.toInt() : int.tryParse('$v');
        if (n != null) limits['$k'] = n;
      });
    }
    return PeerMeta(
      ok: error.isEmpty,
      hostname: '${json['hostname'] ?? ''}',
      models: models,
      labels: labels,
      contextLimits: limits,
      error: error,
    );
  }

  factory PeerMeta.failure(String error) => PeerMeta(
    ok: false,
    hostname: '',
    models: const [],
    labels: const {},
    error: error,
  );
}

/// Một sự kiện Socket.IO do server chuyển tiếp từ máy A (tên có tiền tố `bridge:`)
class BridgeEvent {
  const BridgeEvent({required this.name, required this.data});

  /// Ví dụ `bridge:status`, `bridge:session:summary`, `bridge:fsmount:update`
  final String name;
  final Object? data;
}

/// Phản hồi ACK của sự kiện `bridge:watch` khi xem conversation máy phụ chưa liên kết.
class BridgeWatchAck {
  const BridgeWatchAck({
    required this.ok,
    this.conversationId = '',
    this.error = '',
    this.errorCode = '',
    this.throughCursor = '',
  });

  final bool ok;
  final String conversationId;
  final String error;
  final String errorCode;
  final String throughCursor;

  factory BridgeWatchAck.fromJson(Map<String, dynamic> json) => BridgeWatchAck(
    ok: json['ok'] == true,
    conversationId: '${json['conversationId'] ?? ''}'.trim(),
    error: '${json['error'] ?? ''}',
    errorCode: '${json['errorCode'] ?? json['code'] ?? ''}',
    throughCursor: '${json['throughCursor'] ?? ''}'.trim(),
  );
}

/// Thông báo trong room `bridge-peer:<id>` (`bridge:conversation:resync`, `bridge:conversation:gone`).
class BridgeConversationNotice {
  const BridgeConversationNotice({
    required this.peerConversationId,
    this.reason = '',
  });

  final String peerConversationId;
  final String reason;

  factory BridgeConversationNotice.fromJson(
    Map<String, dynamic> json,
  ) => BridgeConversationNotice(
    peerConversationId:
        '${json['peerConversationId'] ?? json['conversationId'] ?? json['rootId'] ?? ''}'
            .trim(),
    reason: '${json['reason'] ?? json['error'] ?? ''}',
  );
}

/// Tiến trình một lượt đang chạy trên máy A (đọc từ `bridge:conversation:stream`)
class BridgeStreamUpdate {
  const BridgeStreamUpdate({
    required this.conversationId,
    required this.projectPath,
    required this.userPrompt,
    required this.streamingText,
    required this.isRunning,
    required this.activeStepType,
  });

  final String conversationId;
  final String projectPath;
  final String userPrompt;
  final String streamingText;
  final bool isRunning;
  final String activeStepType;

  factory BridgeStreamUpdate.fromJson(Map<String, dynamic> json) =>
      BridgeStreamUpdate(
        conversationId: '${json['conversationId'] ?? ''}',
        projectPath: '${json['projectPath'] ?? ''}',
        userPrompt: '${json['userPrompt'] ?? ''}',
        streamingText: '${json['streamingText'] ?? ''}',
        isRunning: json['isRunning'] == true,
        activeStepType: '${json['activeStepType'] ?? ''}',
      );
}

/// Tóm tắt một conversation trên máy A (sự kiện `bridge:session:summary`)
class BridgeSessionSummary {
  const BridgeSessionSummary({
    required this.id,
    required this.title,
    required this.status,
  });

  final String id;
  final String title;
  final String status;

  factory BridgeSessionSummary.fromJson(Map<String, dynamic> json) =>
      BridgeSessionSummary(
        id: '${json['id'] ?? ''}',
        title: '${json['title'] ?? ''}',
        status: '${json['status'] ?? ''}',
      );
}
