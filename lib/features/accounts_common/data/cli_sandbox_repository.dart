import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/features/accounts_common/domain/cli_sandbox_entities.dart';

/// Chữ ký hàm gọi REST (mặc định [restRequest]); tách ra để test kiểm tra URL/body mà không cần mạng.
typedef CliRestRequest = Future<(int, Map<String, dynamic>)> Function(
  String address,
  String method,
  String path, {
  Map<String, dynamic>? body,
  Duration timeout,
});

/// Repository REST quản lý tài khoản sandbox Claude Code hoặc Codex (mẫu theo `AgySandboxRepositoryImpl`).
class CliSandboxRepositoryImpl implements CliSandboxRepository {
  CliSandboxRepositoryImpl(this.provider, {CliRestRequest? request})
    : _request = request ?? restRequest;

  @override
  final CliSandboxProvider provider;

  final CliRestRequest _request;

  static const _shortTimeout = Duration(seconds: 15);
  static const _writeTimeout = Duration(seconds: 30);

  /// Đường dẫn `PATCH/DELETE` của một tài khoản; `id` được mã hóa an toàn cho URL.
  String _accountPath(String accountId) =>
      '${provider.accountsPath}/${Uri.encodeComponent(accountId)}';

  @override
  Future<CliSandboxResult<CliSandboxAvailability>> fetchAvailability(
    String serverAddress,
  ) => _call(
    serverAddress,
    'GET',
    provider.sandboxPath,
    timeout: _shortTimeout,
    fallbackError: 'Không kiểm tra được hỗ trợ sandbox',
    parse: CliSandboxAvailability.fromJson,
  );

  @override
  Future<CliSandboxResult<List<CliSandboxAccount>>> listAccounts(
    String serverAddress,
  ) => _call(
    serverAddress,
    'GET',
    provider.accountsPath,
    timeout: _shortTimeout,
    fallbackError: 'Không tải được danh sách tài khoản sandbox',
    parse: (body) {
      final rawItems = body['items'];
      return [
        if (rawItems is List)
          for (final item in rawItems)
            if (item is Map)
              CliSandboxAccount.fromJson(Map<String, dynamic>.from(item)),
      ];
    },
  );

  @override
  Future<CliSandboxResult<CliSandboxAccount>> createAccount(
    String serverAddress,
    String label,
  ) => _call(
    serverAddress,
    'POST',
    provider.accountsPath,
    body: {'label': label},
    timeout: _writeTimeout,
    fallbackError: 'Không tạo được tài khoản sandbox',
    parse: CliSandboxAccount.fromJson,
  );

  @override
  Future<CliSandboxResult<CliSandboxAccount>> renameAccount(
    String serverAddress,
    String accountId,
    String label,
  ) => _call(
    serverAddress,
    'PATCH',
    _accountPath(accountId),
    body: {'label': label},
    timeout: _shortTimeout,
    fallbackError: 'Không đổi tên được tài khoản sandbox',
    parse: CliSandboxAccount.fromJson,
  );

  @override
  Future<CliSandboxResult<CliSandboxAccount>> setSharing(
    String serverAddress,
    String accountId, {
    bool? shareGit,
    bool? shareSsh,
  }) {
    final payload = <String, dynamic>{
      'shareGit': ?shareGit,
      'shareSsh': ?shareSsh,
    };
    if (payload.isEmpty) {
      return Future.value(
        CliSandboxResult.failure(
          'Chưa chọn tùy chọn chia sẻ git/ssh cần thay đổi',
        ),
      );
    }
    return _call(
      serverAddress,
      'PATCH',
      _accountPath(accountId),
      body: payload,
      timeout: _writeTimeout,
      fallbackError: 'Không cập nhật được chia sẻ git/ssh',
      parse: CliSandboxAccount.fromJson,
    );
  }

  @override
  Future<CliSandboxResult<void>> deleteAccount(
    String serverAddress,
    String accountId,
  ) => _call<void>(
    serverAddress,
    'DELETE',
    _accountPath(accountId),
    timeout: _writeTimeout,
    fallbackError: 'Không xóa được tài khoản sandbox',
    parse: (_) {},
  );

  @override
  Future<CliSandboxResult<CliConversationAccount>> getConversationAccount(
    String serverAddress,
    String conversationId,
  ) => _call(
    serverAddress,
    'GET',
    '/api/conversation/cli-account?id=${Uri.encodeQueryComponent(conversationId)}',
    timeout: _shortTimeout,
    fallbackError: 'Không đọc được tài khoản của conversation',
    parse: CliConversationAccount.fromJson,
  );

  @override
  Future<CliSandboxResult<CliConversationAccount>> setConversationAccount(
    String serverAddress,
    String conversationId,
    String? accountId,
  ) => _call(
    serverAddress,
    'PUT',
    '/api/conversation/cli-account',
    body: {
      'conversationId': conversationId,
      'provider': provider.key,
      // Rỗng/`null` = gỡ về tài khoản chính Main (server chấp nhận cả `"main"`).
      'accountId': (accountId == null || accountId.trim().isEmpty)
          ? null
          : accountId.trim(),
    },
    timeout: _writeTimeout,
    fallbackError: 'Không đổi được tài khoản của conversation',
    parse: CliConversationAccount.fromJson,
  );

  Future<CliSandboxResult<T>> _call<T>(
    String serverAddress,
    String method,
    String path, {
    Map<String, dynamic>? body,
    required Duration timeout,
    required String fallbackError,
    required T Function(Map<String, dynamic> body) parse,
  }) async {
    try {
      final (status, json) = await _request(
        serverAddress,
        method,
        path,
        body: body,
        timeout: timeout,
      );
      if (status == 200 && json['ok'] != false) {
        return CliSandboxResult.success(parse(json));
      }
      return CliSandboxResult.failure(
        extractError(status, json, fallbackError),
      );
    } catch (e) {
      return CliSandboxResult.failure('Không kết nối được máy chủ: $e');
    }
  }

  /// Lấy thông điệp lỗi của server (`error`), nếu không có thì dùng [fallback] kèm mã HTTP.
  static String extractError(
    int status,
    Map<String, dynamic> body,
    String fallback,
  ) {
    final err = body['error'];
    if (err is String && err.trim().isNotEmpty) return err.trim();
    return '$fallback (HTTP $status)';
  }
}
