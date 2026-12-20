/// Kết quả kiểm tra webhook do Telegram trả về (từ getWebhookInfo) sau khi đặt webhook
class TelegramVerification {
  const TelegramVerification({
    required this.ok,
    required this.outcome,
    required this.hint,
  });

  final bool ok;
  final String outcome;
  final String hint;

  factory TelegramVerification.fromJson(Map<String, dynamic> json) =>
      TelegramVerification(
        ok: json['ok'] == true,
        outcome: '${json['outcome'] ?? ''}',
        hint: '${json['hint'] ?? ''}',
      );
}

/// Người dùng đã nhắn tin riêng với bot. Chỉ người được cho phép mới có prompt được xử lý.
class TelegramUser {
  const TelegramUser({
    required this.userId,
    required this.username,
    required this.displayName,
    required this.allowed,
    required this.messageCount,
    required this.lastSeen,
  });

  final String userId;
  final String username;
  final String displayName;
  final bool allowed;
  final int messageCount;
  final String lastSeen;

  /// Tên hiển thị; thiếu thì dùng @username, rồi tới id
  String get label {
    if (displayName.trim().isNotEmpty) return displayName.trim();
    if (username.trim().isNotEmpty) return '@${username.trim()}';
    return userId;
  }

  factory TelegramUser.fromJson(Map<String, dynamic> json) => TelegramUser(
    userId: '${json['userId'] ?? ''}',
    username: '${json['username'] ?? ''}',
    displayName: '${json['displayName'] ?? ''}',
    allowed: json['allowed'] == true,
    messageCount: (json['messageCount'] as num?)?.toInt() ?? 0,
    lastSeen: '${json['lastSeen'] ?? ''}',
  );
}

/// Trạng thái màn Telegram Bot (`GET /api/telegram/state`)
/// Bot là ai, lấy từ `getMe` (`GET /api/telegram/state` → `bot`, hoặc `POST /api/telegram/bot/refresh`)
class TelegramBotInfo {
  const TelegramBotInfo({
    required this.id,
    required this.firstName,
    required this.username,
  });

  final String id;
  final String firstName;

  /// Tên đăng nhập của bot, không kèm `@`
  final String username;

  /// Tên hiển thị: tên của bot, rồi tới `@username`, cuối cùng là id
  String get label {
    if (firstName.trim().isNotEmpty) return firstName;
    if (username.isNotEmpty) return '@$username';
    return id;
  }

  /// Dòng chi tiết dưới tên
  String get detail => username.isNotEmpty ? '@$username · ID $id' : 'ID $id';

  factory TelegramBotInfo.fromJson(Map<String, dynamic> json) =>
      TelegramBotInfo(
        id: '${json['id'] ?? ''}',
        firstName: '${json['firstName'] ?? ''}',
        username: '${json['username'] ?? ''}',
      );
}

class TelegramBotState {
  const TelegramBotState({
    required this.ok,
    required this.error,
    required this.hasToken,
    required this.tokenHint,
    this.bot,
    required this.url,
    required this.model,
    required this.secret,
    required this.webhookEndpoint,
    required this.registeredUrl,
    required this.verification,
    required this.workspaceRoot,
    required this.users,
  });

  final bool ok;
  final String error;
  final bool hasToken;

  /// Bốn ký tự cuối của token đã lưu
  final String tokenHint;

  /// `@username` của bot (lấy khi đặt webhook); rỗng nếu chưa có
  /// Bot là ai (từ getMe); `null` khi chưa lấy được
  final TelegramBotInfo? bot;
  final String url;
  final String model;
  final String secret;

  /// Địa chỉ webhook dựng từ URL đã lưu (rỗng nếu chưa có URL)
  final String webhookEndpoint;

  /// Địa chỉ Telegram đã nhận (rỗng nếu chưa đặt webhook)
  final String registeredUrl;
  final TelegramVerification? verification;
  final String workspaceRoot;
  final List<TelegramUser> users;

  static const empty = TelegramBotState(
    ok: false,
    error: '',
    hasToken: false,
    tokenHint: '',
    bot: null,
    url: '',
    model: '',
    secret: '',
    webhookEndpoint: '',
    registeredUrl: '',
    verification: null,
    workspaceRoot: '',
    users: [],
  );

  factory TelegramBotState.failure(String error) => TelegramBotState(
    ok: false,
    error: error,
    hasToken: false,
    tokenHint: '',
    bot: null,
    url: '',
    model: '',
    secret: '',
    webhookEndpoint: '',
    registeredUrl: '',
    verification: null,
    workspaceRoot: '',
    users: const [],
  );

  factory TelegramBotState.fromJson(Map<String, dynamic> json) {
    final v = json['verification'];
    return TelegramBotState(
      ok: json['ok'] == true,
      error: '${json['error'] ?? ''}',
      hasToken: json['hasToken'] == true,
      tokenHint: '${json['tokenHint'] ?? ''}',
      bot: json['bot'] is Map
          ? TelegramBotInfo.fromJson(Map<String, dynamic>.from(json['bot'] as Map))
          : null,
      url: '${json['url'] ?? ''}',
      model: '${json['model'] ?? ''}',
      secret: '${json['secret'] ?? ''}',
      webhookEndpoint: '${json['webhookEndpoint'] ?? ''}',
      registeredUrl: '${json['registeredUrl'] ?? ''}',
      verification: v is Map
          ? TelegramVerification.fromJson(Map<String, dynamic>.from(v))
          : null,
      workspaceRoot: '${json['workspaceRoot'] ?? ''}',
      users: ((json['users'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => TelegramUser.fromJson(Map<String, dynamic>.from(e)))
          .toList(),
    );
  }
}
