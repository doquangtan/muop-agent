/// Trạng thái đăng nhập OpenAI Codex trên server (socket `codex:auth:update`,
/// ack `codex:auth:*`, và REST `/api/codex/auth/*`).
class CodexAuthState {
  const CodexAuthState({
    required this.ok,
    required this.loggedIn,
    this.email = '',
    this.planType = '',
    required this.loginUrl,
    required this.error,
    this.phase = 'idle',
  });

  final bool ok;
  final bool loggedIn;

  /// Email tài khoản ChatGPT đã đăng nhập (nếu có)
  final String email;

  /// Gói dịch vụ: plus, pro, team, free... (nếu có)
  final String planType;

  /// Link đăng nhập ChatGPT đang chờ người dùng hoàn tất trên trình duyệt
  final String loginUrl;
  final String error;

  /// idle | logged_out | waiting_login | logged_in | cancelled | failed
  final String phase;

  /// Đang chờ người dùng hoàn tất đăng nhập trên trình duyệt
  bool get awaitingLogin => loginUrl.isNotEmpty || phase == 'waiting_login';

  factory CodexAuthState.failure(String error) => CodexAuthState(
        ok: false,
        loggedIn: false,
        email: '',
        planType: '',
        loginUrl: '',
        error: error,
        phase: 'failed',
      );

  factory CodexAuthState.fromJson(Map<String, dynamic> json) => CodexAuthState(
        ok: json['ok'] == true,
        loggedIn: json['loggedIn'] == true,
        email: '${json['email'] ?? ''}',
        planType: '${json['planType'] ?? ''}',
        loginUrl: '${json['loginUrl'] ?? ''}',
        error: '${json['error'] ?? ''}',
        phase: '${json['phase'] ?? 'idle'}',
      );
}

/// Giao tiếp trạng thái và thao tác đăng nhập OpenAI Codex với server.
abstract class CodexAuthRepository {
  /// Luồng cập nhật realtime từ server (`codex:auth:update`).
  Stream<CodexAuthState> get updates;

  /// Hỏi trạng thái hiện tại qua socket ack (`codex:auth:status`).
  Future<CodexAuthState> fetchStatus();

  /// Đối soát trạng thái thật từ máy chủ qua `GET /api/codex/auth/status`.
  Future<CodexAuthState?> fetchStatusRest(String serverAddress);

  /// Bắt đầu đăng nhập ChatGPT (`codex:auth:start`), trả `loginUrl` để mở trình duyệt.
  Future<CodexAuthState> startLogin();

  /// Hủy lần đăng nhập đang chờ (`codex:auth:cancel`).
  Future<CodexAuthState> cancelLogin();

  /// Đăng xuất tài khoản Codex (`codex:auth:logout`).
  Future<CodexAuthState> logout();
}
