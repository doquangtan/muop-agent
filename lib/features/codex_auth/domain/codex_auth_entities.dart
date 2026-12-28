import 'dart:async';

import 'package:muop_agent/features/accounts_common/domain/cli_sandbox_entities.dart';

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
    this.accountId = '',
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

  /// Id tài khoản sandbox (`sb-...`) mà trạng thái này thuộc về; rỗng = tài khoản chính Main
  /// (server cũ không trả `accountId` nên cũng là Main).
  final String accountId;

  /// Trạng thái của tài khoản chính Main (không phải sandbox).
  bool get isMain => accountId.isEmpty;

  /// Đang chờ người dùng hoàn tất đăng nhập trên trình duyệt
  bool get awaitingLogin => loginUrl.isNotEmpty || phase == 'waiting_login';

  factory CodexAuthState.failure(String error, {String accountId = ''}) =>
      CodexAuthState(
        accountId: accountId,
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
    accountId: normalizeCliAccountId(json['accountId']),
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

/// Mở rộng [CodexAuthRepository] cho tài khoản sandbox: mọi lệnh nhận `accountId` (`sb-...`).
/// [CodexAuthRepository.updates] chỉ phát trạng thái của Main; sự kiện sandbox đi qua [updatesFor].
abstract class CodexSandboxAuthRepository extends CodexAuthRepository {
  /// Luồng cập nhật của một tài khoản (`''` = Main). Sự kiện của tài khoản khác bị bỏ.
  Stream<CodexAuthState> updatesFor(String accountId);

  /// Mọi cập nhật của các tài khoản sandbox (không gồm Main).
  Stream<CodexAuthState> get sandboxUpdates;

  Future<CodexAuthState> fetchStatusFor(String accountId);

  /// Đối soát qua `GET /api/codex/auth/status?accountId=`.
  Future<CodexAuthState?> fetchStatusRestFor(
    String serverAddress,
    String accountId,
  );

  Future<CodexAuthState> startLoginFor(String accountId);

  Future<CodexAuthState> cancelLoginFor(String accountId);

  Future<CodexAuthState> logoutFor(String accountId);
}
