import 'package:muop_agent/features/agy_auth/domain/agy_auth_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';

/// Khả năng chạy tài khoản Antigravity trong sandbox `bwrap` trên máy chủ (`GET /api/agy/sandbox`).
class AgySandboxAvailability {
  const AgySandboxAvailability({
    required this.supported,
    this.bwrapPath = '',
    this.reason = '',
    this.platform = '',
  });

  final bool supported;

  /// Đường dẫn `bwrap` đã dò được trên server, rỗng nếu không hỗ trợ.
  final String bwrapPath;

  /// Lý do tiếng Việt khi [supported] là `false` (ví dụ "Không tìm thấy bwrap...").
  final String reason;

  /// Nền tảng server nếu server trả về (ví dụ `linux`, `macos`, `windows`); có thể rỗng.
  final String platform;

  /// Server không phải Linux (macOS/Windows): ẩn mục Tài khoản sandbox thay vì báo thiếu `bwrap`.
  bool get isNonLinuxServer {
    if (supported) return false;
    final normalizedPlatform = platform.trim().toLowerCase();
    if (normalizedPlatform.isNotEmpty && normalizedPlatform != 'linux') {
      return true;
    }
    final normalizedReason = reason.trim().toLowerCase();
    return normalizedReason == 'sandbox chỉ hỗ trợ linux' ||
        normalizedReason.contains('chỉ hỗ trợ linux');
  }

  factory AgySandboxAvailability.fromJson(Map<String, dynamic> json) =>
      AgySandboxAvailability(
        supported: json['supported'] == true,
        bwrapPath: '${json['bwrapPath'] ?? ''}',
        reason: '${json['reason'] ?? ''}',
        platform: '${json['platform'] ?? ''}',
      );
}

/// Một tài khoản Antigravity chạy trong sandbox `bwrap` riêng (`GET /api/agy/sandbox/accounts`).
class AgySandboxAccount {
  const AgySandboxAccount({
    required this.id,
    required this.label,
    this.email = '',
    this.plan = '',
    this.loggedIn = false,
    this.hubRunning = false,
    this.enabled = true,
    this.shareGit = false,
    this.shareSsh = false,
    this.keyringReady = true,
  });

  final String id;
  final String label;
  final String email;
  final String plan;
  final bool loggedIn;
  final bool hubRunning;
  final bool enabled;

  /// Chia sẻ `~/.git-credentials` và `~/.config/git` chỉ đọc vào sandbox (mặc định tắt).
  final bool shareGit;

  /// Chia sẻ `~/.ssh` chỉ đọc và socket `SSH_AUTH_SOCK` vào sandbox (mặc định tắt).
  final bool shareSsh;

  /// Phiên D-Bus + keyring riêng của tài khoản đã sẵn sàng; thiếu ở JSON server cũ thì coi là `true`.
  final bool keyringReady;

  factory AgySandboxAccount.fromJson(Map<String, dynamic> json) =>
      AgySandboxAccount(
        id: '${json['id'] ?? ''}',
        label: '${json['label'] ?? ''}',
        email: '${json['email'] ?? ''}',
        plan: '${json['plan'] ?? ''}',
        loggedIn: json['loggedIn'] == true,
        hubRunning: json['hubRunning'] == true,
        enabled: json['enabled'] != false,
        shareGit: json['shareGit'] == true,
        shareSsh: json['shareSsh'] == true,
        keyringReady: json['keyringReady'] != false,
      );

  AgySandboxAccount copyWith({
    String? id,
    String? label,
    String? email,
    String? plan,
    bool? loggedIn,
    bool? hubRunning,
    bool? enabled,
    bool? shareGit,
    bool? shareSsh,
    bool? keyringReady,
  }) =>
      AgySandboxAccount(
        id: id ?? this.id,
        label: label ?? this.label,
        email: email ?? this.email,
        plan: plan ?? this.plan,
        loggedIn: loggedIn ?? this.loggedIn,
        hubRunning: hubRunning ?? this.hubRunning,
        enabled: enabled ?? this.enabled,
        shareGit: shareGit ?? this.shareGit,
        shareSsh: shareSsh ?? this.shareSsh,
        keyringReady: keyringReady ?? this.keyringReady,
      );
}

/// Cập nhật trạng thái đăng nhập của một tài khoản sandbox (socket `agy:auth:update` kèm `accountId`).
class AgySandboxAuthUpdate {
  const AgySandboxAuthUpdate({
    required this.accountId,
    required this.state,
  });

  final String accountId;
  final AgyAuthState state;

  /// Trả `null` nếu payload không có `accountId` (event của tài khoản agy chính).
  static AgySandboxAuthUpdate? tryFromJson(Map<String, dynamic> json) {
    final accountId = '${json['accountId'] ?? ''}'.trim();
    if (accountId.isEmpty) return null;
    return AgySandboxAuthUpdate(
      accountId: accountId,
      state: AgyAuthState.fromJson(json),
    );
  }
}

/// Kết quả thao tác REST có thông điệp lỗi tiếng Việt khi thất bại.
class AgySandboxResult<T> {
  const AgySandboxResult._({
    required this.ok,
    this.data,
    this.error = '',
  });

  factory AgySandboxResult.success(T data) =>
      AgySandboxResult._(ok: true, data: data);

  factory AgySandboxResult.failure(String error) =>
      AgySandboxResult._(ok: false, error: error);

  final bool ok;
  final T? data;
  final String error;
}

/// Giao tiếp REST + Socket.IO cho danh sách và đăng nhập tài khoản sandbox agy.
abstract class AgySandboxRepository {
  /// Luồng cập nhật trạng thái đăng nhập của tài khoản sandbox (`agy:auth:update` có `accountId`).
  Stream<AgySandboxAuthUpdate> get authUpdates;

  /// Tín hiệu kết nối lại socket để màn hình tự đối soát trạng thái từ máy chủ.
  Stream<void> get reconnectEvents => const Stream.empty();

  /// Kiểm tra máy chủ có chạy được sandbox `bwrap` không (`GET /api/agy/sandbox`).
  Future<AgySandboxResult<AgySandboxAvailability>> fetchAvailability(
    String serverAddress,
  );

  /// Danh sách tài khoản sandbox hiện có (`GET /api/agy/sandbox/accounts`).
  Future<AgySandboxResult<List<AgySandboxAccount>>> listAccounts(
    String serverAddress,
  );

  /// Tạo tài khoản sandbox mới (`POST /api/agy/sandbox/accounts`).
  Future<AgySandboxResult<AgySandboxAccount>> createAccount(
    String serverAddress,
    String label,
  );

  /// Đổi tên tài khoản sandbox (`PATCH /api/agy/sandbox/accounts/:id`).
  Future<AgySandboxResult<AgySandboxAccount>> renameAccount(
    String serverAddress,
    String accountId,
    String label,
  );

  /// Xóa tài khoản sandbox (`DELETE /api/agy/sandbox/accounts/:id`).
  Future<AgySandboxResult<void>> deleteAccount(
    String serverAddress,
    String accountId,
  );

  /// Lấy trạng thái đăng nhập hiện tại của tài khoản sandbox (`GET .../auth/status`).
  Future<AgyAuthState> fetchAuthStatus(
    String serverAddress,
    String accountId,
  );

  /// Bắt đầu đăng nhập cho tài khoản sandbox (`POST .../auth/login/start`).
  Future<AgyAuthState> startLogin(
    String serverAddress,
    String accountId,
  );

  /// Gửi mã xác thực OAuth cho tài khoản sandbox (`POST .../auth/login/submit`).
  Future<AgyAuthState> submitCode(
    String serverAddress,
    String accountId,
    String code,
  );

  /// Hủy phiên đăng nhập đang chờ của tài khoản sandbox (`POST .../auth/login/cancel`).
  Future<AgyAuthState> cancelLogin(
    String serverAddress,
    String accountId,
  );

  /// Đăng xuất tài khoản sandbox (`POST .../auth/logout`).
  Future<AgyAuthState> logout(
    String serverAddress,
    String accountId,
  );

  /// Đọc quota của tài khoản sandbox (`GET /api/quota/agy?accountId=<id>`).
  Future<QuotaReport?> fetchQuota(
    String serverAddress,
    String accountId,
  );
}

/// Giao diện bật/tắt tùy chọn chia sẻ git/ssh của tài khoản sandbox (`PATCH /api/agy/sandbox/accounts/:id`).
abstract class AgySandboxSharingRepository implements AgySandboxRepository {
  /// Cập nhật cờ `shareGit` và/hoặc `shareSsh` (`PATCH /api/agy/sandbox/accounts/:id`).
  Future<AgySandboxResult<AgySandboxAccount>> setSharing(
    String serverAddress,
    String accountId, {
    bool? shareGit,
    bool? shareSsh,
  });
}

/// Mở rộng trên [AgySandboxRepository] để gọi `setSharing` thống nhất, không phá các fake chỉ dùng danh sách.
extension AgySandboxRepositorySharing on AgySandboxRepository {
  Future<AgySandboxResult<AgySandboxAccount>> setSharing(
    String serverAddress,
    String accountId, {
    bool? shareGit,
    bool? shareSsh,
  }) {
    final self = this;
    if (self is AgySandboxSharingRepository) {
      final AgySandboxSharingRepository sharingRepo = self;
      return sharingRepo.setSharing(
        serverAddress,
        accountId,
        shareGit: shareGit,
        shareSsh: shareSsh,
      );
    }
    return Future.value(
      AgySandboxResult.failure(
        'Kho dữ liệu hiện tại không hỗ trợ đổi chia sẻ git/ssh',
      ),
    );
  }
}
