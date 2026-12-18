/// Kết quả kiểm tra endpoint do Zalo trả về sau khi đặt webhook
class ZaloVerification {
  const ZaloVerification({
    required this.ok,
    required this.outcome,
    required this.hint,
  });

  final bool ok;
  final String outcome;
  final String hint;

  factory ZaloVerification.fromJson(Map<String, dynamic> json) =>
      ZaloVerification(
        ok: json['ok'] == true,
        outcome: '${json['outcome'] ?? ''}',
        hint: '${json['hint'] ?? ''}',
      );
}

/// Thành viên đã gửi tin trong nhóm Zalo; được chọn để nhận xử lý prompt
class ZaloUser {
  const ZaloUser({
    required this.userId,
    required this.displayName,
    required this.messageCount,
    required this.lastSeen,
  });

  final String userId;
  final String displayName;
  final int messageCount;
  final String lastSeen;

  /// Tên hiển thị; nếu Zalo không gửi tên thì dùng id
  String get label => displayName.trim().isEmpty ? userId : displayName;

  factory ZaloUser.fromJson(Map<String, dynamic> json) => ZaloUser(
    userId: '${json['userId'] ?? ''}',
    displayName: '${json['displayName'] ?? ''}',
    messageCount: (json['messageCount'] as num?)?.toInt() ?? 0,
    lastSeen: '${json['lastSeen'] ?? ''}',
  );
}

/// Nhóm Zalo đã gặp qua webhook: thư mục project và conversation gắn với nhóm
class ZaloGroup {
  const ZaloGroup({
    required this.chatId,
    this.chatType = 'GROUP',
    required this.folderPath,
    required this.conversationId,
    required this.selectedUserId,
    required this.users,
  });

  final String chatId;

  /// `PRIVATE` (chat riêng với bot) hoặc `GROUP`
  final String chatType;
  final String folderPath;

  /// Rỗng tới khi lượt đầu tiên của nhóm được chạy
  final String conversationId;
  final String selectedUserId;
  final List<ZaloUser> users;

  factory ZaloGroup.fromJson(Map<String, dynamic> json) => ZaloGroup(
    chatId: '${json['chatId'] ?? ''}',
    chatType: '${json['chatType'] ?? 'GROUP'}',
    folderPath: '${json['folderPath'] ?? ''}',
    conversationId: '${json['conversationId'] ?? ''}',
    selectedUserId: '${json['selectedUserId'] ?? ''}',
    users: ((json['users'] as List?) ?? const [])
        .whereType<Map>()
        .map((e) => ZaloUser.fromJson(Map<String, dynamic>.from(e)))
        .toList(),
  );
}

/// Trạng thái màn Zalo Bot (`GET /api/zalobot/state`)
class ZaloBotState {
  const ZaloBotState({
    required this.ok,
    required this.error,
    required this.hasToken,
    required this.tokenHint,
    required this.url,
    required this.model,
    required this.secret,
    required this.webhookEndpoint,
    required this.registeredUrl,
    required this.verification,
    required this.workspaceRoot,
    required this.groups,
  });

  final bool ok;
  final String error;
  final bool hasToken;

  /// Bốn ký tự cuối của token đã lưu
  final String tokenHint;
  final String url;
  final String model;
  final String secret;

  /// Địa chỉ webhook dựng từ URL đã lưu (rỗng nếu chưa có URL)
  final String webhookEndpoint;

  /// Địa chỉ Zalo đã nhận (rỗng nếu chưa set)
  final String registeredUrl;
  final ZaloVerification? verification;
  final String workspaceRoot;
  final List<ZaloGroup> groups;

  static const empty = ZaloBotState(
    ok: false,
    error: '',
    hasToken: false,
    tokenHint: '',
    url: '',
    model: '',
    secret: '',
    webhookEndpoint: '',
    registeredUrl: '',
    verification: null,
    workspaceRoot: '',
    groups: [],
  );

  factory ZaloBotState.failure(String error) => ZaloBotState(
    ok: false,
    error: error,
    hasToken: false,
    tokenHint: '',
    url: '',
    model: '',
    secret: '',
    webhookEndpoint: '',
    registeredUrl: '',
    verification: null,
    workspaceRoot: '',
    groups: const [],
  );

  factory ZaloBotState.fromJson(Map<String, dynamic> json) {
    final v = json['verification'];
    return ZaloBotState(
      ok: json['ok'] == true,
      error: '${json['error'] ?? ''}',
      hasToken: json['hasToken'] == true,
      tokenHint: '${json['tokenHint'] ?? ''}',
      url: '${json['url'] ?? ''}',
      model: '${json['model'] ?? ''}',
      secret: '${json['secret'] ?? ''}',
      webhookEndpoint: '${json['webhookEndpoint'] ?? ''}',
      registeredUrl: '${json['registeredUrl'] ?? ''}',
      verification: v is Map
          ? ZaloVerification.fromJson(Map<String, dynamic>.from(v))
          : null,
      workspaceRoot: '${json['workspaceRoot'] ?? ''}',
      groups: ((json['groups'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => ZaloGroup.fromJson(Map<String, dynamic>.from(e)))
          .toList(),
    );
  }
}
