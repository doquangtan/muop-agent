import 'package:muop_agent/features/accounts_common/domain/cli_sandbox_entities.dart';

/// Trạng thái đăng nhập Claude Code CLI trên server (socket `claude:auth:update` và ack `claude:auth:*`)
class ClaudeAuthState {
  const ClaudeAuthState({
    required this.ok,
    required this.loggedIn,
    this.email = '',
    this.subscriptionType = '',
    required this.loginUrl,
    required this.error,
    this.phase = '',
    this.accountId = '',
  });

  final bool ok;
  final bool loggedIn;

  /// Email tài khoản đã đăng nhập (nếu có)
  final String email;

  /// Gói dịch vụ: pro, team, enterprise, free... (nếu có)
  final String subscriptionType;

  /// Link đăng nhập Anthropic OAuth đang chờ mã xác thực (rỗng nếu không có phiên đăng nhập)
  final String loginUrl;
  final String error;

  /// idle | logged_out | waiting_code | verifying | logged_in | failed | cancelled | expired
  final String phase;

  /// Id tài khoản sandbox (`sb-...`) mà trạng thái này thuộc về; rỗng = tài khoản chính Main
  /// (server cũ không trả `accountId` nên cũng là Main).
  final String accountId;

  /// Trạng thái của tài khoản chính Main (không phải sandbox).
  bool get isMain => accountId.isEmpty;

  bool get awaitingCode => loginUrl.isNotEmpty;

  bool get verifying => phase == 'verifying';

  factory ClaudeAuthState.failure(String error, {String accountId = ''}) =>
      ClaudeAuthState(
        accountId: accountId,
        ok: false,
        loggedIn: false,
        email: '',
        subscriptionType: '',
        loginUrl: '',
        error: error,
        phase: 'failed',
      );

  factory ClaudeAuthState.fromJson(Map<String, dynamic> json) =>
      ClaudeAuthState(
        ok: json['ok'] == true,
        loggedIn: json['loggedIn'] == true,
        email: '${json['email'] ?? ''}',
        subscriptionType: '${json['subscriptionType'] ?? ''}',
        loginUrl: '${json['loginUrl'] ?? ''}',
        error: '${json['error'] ?? ''}',
        phase: '${json['phase'] ?? ''}',
        accountId: normalizeCliAccountId(json['accountId']),
      );
}
