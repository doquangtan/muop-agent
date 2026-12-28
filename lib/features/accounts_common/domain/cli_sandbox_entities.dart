/// Provider CLI có tài khoản sandbox `bwrap` (khớp `provider` của server: `claude-cli`, `codex`).
enum CliSandboxProvider {
  claude('claude-cli', 'claude'),
  codex('codex', 'codex');

  const CliSandboxProvider(this.key, this.apiSegment);

  /// Khóa provider lưu trong DB và dùng trên API/model id (`claude-cli`, `codex`).
  final String key;

  /// Đoạn đường dẫn REST: `/api/<apiSegment>/sandbox...`.
  final String apiSegment;

  /// Đường dẫn gốc của sandbox: `/api/claude/sandbox` hoặc `/api/codex/sandbox`.
  String get sandboxPath => '/api/$apiSegment/sandbox';

  /// Danh sách tài khoản: `/api/<provider>/sandbox/accounts`.
  String get accountsPath => '$sandboxPath/accounts';

  /// Đọc provider từ chuỗi server (`claude-cli`, `claude`, `codex`); `null` nếu không nhận ra.
  static CliSandboxProvider? tryParse(Object? raw) {
    switch ('${raw ?? ''}'.trim().toLowerCase()) {
      case 'claude-cli':
      case 'claude':
        return CliSandboxProvider.claude;
      case 'codex':
        return CliSandboxProvider.codex;
    }
    return null;
  }
}

/// Khả năng chạy Claude/Codex trong sandbox `bwrap` (`GET /api/{claude,codex}/sandbox`).
class CliSandboxAvailability {
  const CliSandboxAvailability({
    required this.supported,
    this.bwrapPath = '',
    this.reason = '',
    this.platform = '',
  });

  final bool supported;

  /// Đường dẫn `bwrap` dò được trên server, rỗng nếu không hỗ trợ.
  final String bwrapPath;

  /// Lý do tiếng Việt khi [supported] là `false`.
  final String reason;

  /// Nền tảng server nếu có (`linux`, `macos`, ...); server hiện tại có thể không trả.
  final String platform;

  /// Server không phải Linux: ẩn mục sandbox thay vì báo thiếu `bwrap`.
  bool get isNonLinuxServer {
    if (supported) return false;
    final normalizedPlatform = platform.trim().toLowerCase();
    if (normalizedPlatform.isNotEmpty && normalizedPlatform != 'linux') {
      return true;
    }
    return reason.trim().toLowerCase().contains('chỉ hỗ trợ linux');
  }

  factory CliSandboxAvailability.fromJson(Map<String, dynamic> json) =>
      CliSandboxAvailability(
        supported: json['supported'] == true,
        bwrapPath: '${json['bwrapPath'] ?? ''}',
        reason: '${json['reason'] ?? ''}',
        platform: '${json['platform'] ?? ''}',
      );
}

/// Một tài khoản Claude Code hoặc Codex chạy trong sandbox `bwrap` riêng.
class CliSandboxAccount {
  const CliSandboxAccount({
    required this.id,
    required this.label,
    this.provider = '',
    this.loggedIn = false,
    this.email = '',
    this.plan = '',
    this.shareGit = false,
    this.shareSsh = false,
    this.processRunning = false,
    this.supported = true,
  });

  final String id;
  final String label;

  /// `claude-cli` hoặc `codex`; rỗng nếu server không trả.
  final String provider;
  final bool loggedIn;
  final String email;
  final String plan;

  /// Chia sẻ `~/.git-credentials` và `~/.config/git` chỉ đọc vào sandbox (mặc định tắt).
  final bool shareGit;

  /// Chia sẻ `~/.ssh` và socket `SSH_AUTH_SOCK` chỉ đọc vào sandbox (mặc định tắt).
  final bool shareSsh;

  /// Có tiến trình CLI đang chạy cho riêng tài khoản này (JSON cũ dùng `hubRunning`).
  final bool processRunning;

  /// Máy chủ có hỗ trợ sandbox `bwrap`; thiếu trường thì coi là `true`.
  final bool supported;

  /// Parse JSON camelCase, chịu được JSON thiếu trường hoặc sai kiểu.
  factory CliSandboxAccount.fromJson(Map<String, dynamic> json) =>
      CliSandboxAccount(
        id: '${json['id'] ?? ''}',
        label: '${json['label'] ?? ''}',
        provider: '${json['provider'] ?? ''}',
        loggedIn: json['loggedIn'] == true,
        email: '${json['email'] ?? ''}',
        plan: '${json['plan'] ?? ''}',
        shareGit: json['shareGit'] == true,
        shareSsh: json['shareSsh'] == true,
        processRunning:
            json['processRunning'] == true || json['hubRunning'] == true,
        supported: json['supported'] != false,
      );

  CliSandboxAccount copyWith({
    String? id,
    String? label,
    String? provider,
    bool? loggedIn,
    String? email,
    String? plan,
    bool? shareGit,
    bool? shareSsh,
    bool? processRunning,
    bool? supported,
  }) => CliSandboxAccount(
    id: id ?? this.id,
    label: label ?? this.label,
    provider: provider ?? this.provider,
    loggedIn: loggedIn ?? this.loggedIn,
    email: email ?? this.email,
    plan: plan ?? this.plan,
    shareGit: shareGit ?? this.shareGit,
    shareSsh: shareSsh ?? this.shareSsh,
    processRunning: processRunning ?? this.processRunning,
    supported: supported ?? this.supported,
  );
}

/// Liên kết conversation ↔ tài khoản sandbox (`GET/PUT /api/conversation/cli-account`).
/// `accountId` rỗng nghĩa là dùng tài khoản chính Main.
class CliConversationAccount {
  const CliConversationAccount({
    required this.conversationId,
    this.provider = '',
    this.accountId = '',
  });

  final String conversationId;
  final String provider;
  final String accountId;

  bool get isMain => accountId.isEmpty;

  factory CliConversationAccount.fromJson(Map<String, dynamic> json) =>
      CliConversationAccount(
        conversationId: '${json['conversationId'] ?? ''}',
        provider: '${json['provider'] ?? ''}',
        accountId: '${json['accountId'] ?? ''}'.trim(),
      );
}

/// Kết quả thao tác REST; thất bại có thông điệp tiếng Việt.
class CliSandboxResult<T> {
  const CliSandboxResult._({required this.ok, this.data, this.error = ''});

  factory CliSandboxResult.success(T data) =>
      CliSandboxResult._(ok: true, data: data);

  factory CliSandboxResult.failure(String error) =>
      CliSandboxResult._(ok: false, error: error);

  final bool ok;
  final T? data;
  final String error;
}

/// Quản lý tài khoản sandbox Claude Code/Codex qua REST. Mỗi instance gắn với một provider.
abstract class CliSandboxRepository {
  CliSandboxProvider get provider;

  /// Máy chủ có chạy được sandbox không (`GET /api/<provider>/sandbox`).
  Future<CliSandboxResult<CliSandboxAvailability>> fetchAvailability(
    String serverAddress,
  );

  /// Danh sách tài khoản (`GET /api/<provider>/sandbox/accounts`).
  Future<CliSandboxResult<List<CliSandboxAccount>>> listAccounts(
    String serverAddress,
  );

  /// Tạo tài khoản mới (`POST /api/<provider>/sandbox/accounts`).
  Future<CliSandboxResult<CliSandboxAccount>> createAccount(
    String serverAddress,
    String label,
  );

  /// Đổi tên (`PATCH /api/<provider>/sandbox/accounts/:id`).
  Future<CliSandboxResult<CliSandboxAccount>> renameAccount(
    String serverAddress,
    String accountId,
    String label,
  );

  /// Bật/tắt chia sẻ git/ssh (`PATCH /api/<provider>/sandbox/accounts/:id`).
  Future<CliSandboxResult<CliSandboxAccount>> setSharing(
    String serverAddress,
    String accountId, {
    bool? shareGit,
    bool? shareSsh,
  });

  /// Xóa tài khoản (`DELETE /api/<provider>/sandbox/accounts/:id`).
  Future<CliSandboxResult<void>> deleteAccount(
    String serverAddress,
    String accountId,
  );

  /// Tài khoản đang gắn với conversation (`GET /api/conversation/cli-account?id=`).
  Future<CliSandboxResult<CliConversationAccount>> getConversationAccount(
    String serverAddress,
    String conversationId,
  );

  /// Gắn tài khoản cho conversation; `accountId` rỗng/`null` gỡ về Main
  /// (`PUT /api/conversation/cli-account`). Server trả 409 khi conversation đang chạy lượt.
  Future<CliSandboxResult<CliConversationAccount>> setConversationAccount(
    String serverAddress,
    String conversationId,
    String? accountId,
  );
}

/// Chuẩn hóa `accountId` từ server: rỗng, `null` hoặc `main` → chuỗi rỗng (tài khoản chính Main).
String normalizeCliAccountId(Object? raw) {
  final id = '${raw ?? ''}'.trim();
  return id.toLowerCase() == 'main' ? '' : id;
}

/// Lấy payload đầu tiên của event/ack Socket.IO (có thể là `List` bọc ngoài) dưới dạng map; `null` nếu sai kiểu.
Map<String, dynamic>? cliEventMap(dynamic raw) {
  final value = raw is List ? (raw.isEmpty ? null : raw.first) : raw;
  return value is Map ? Map<String, dynamic>.from(value) : null;
}
