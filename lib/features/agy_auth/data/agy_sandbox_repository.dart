import 'dart:async';

import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_auth_entities.dart';
import 'package:muop_agent/features/agy_auth/domain/agy_sandbox_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';

/// Repository gọi REST của sandbox agy (T3/T4) và nghe socket `agy:auth:update` có `accountId`.
class AgySandboxRepositoryImpl
    implements AgySandboxRepository, AgySandboxSharingRepository {
  AgySandboxRepositoryImpl(this._gateway);

  final SocketTransport _gateway;

  static const _shortTimeout = Duration(seconds: 15);
  static const _writeTimeout = Duration(seconds: 30);
  static const _authTimeout = Duration(seconds: 150);
  static const _quotaTimeout = Duration(seconds: 60);

  @override
  Stream<AgySandboxAuthUpdate> get authUpdates => _gateway
      .on('agy:auth:update')
      .map(parseAuthUpdate)
      .where((u) => u != null)
      .cast<AgySandboxAuthUpdate>();

  @override
  Stream<void> get reconnectEvents => _gateway.connectEvents;

  /// Bóc tách payload socket `agy:auth:update`; trả `null` nếu không phải tài khoản sandbox.
  static AgySandboxAuthUpdate? parseAuthUpdate(dynamic raw) {
    final value = raw is List ? (raw.isEmpty ? null : raw.first) : raw;
    if (value is! Map) return null;
    return AgySandboxAuthUpdate.tryFromJson(Map<String, dynamic>.from(value));
  }

  @override
  Future<AgySandboxResult<AgySandboxAvailability>> fetchAvailability(
    String serverAddress,
  ) async {
    try {
      final (status, body) = await restRequest(
        serverAddress,
        'GET',
        '/api/agy/sandbox',
        timeout: _shortTimeout,
      );
      if (status == 200) {
        return AgySandboxResult.success(AgySandboxAvailability.fromJson(body));
      }
      return AgySandboxResult.failure(
        _extractError(status, body, 'Không kiểm tra được hỗ trợ sandbox'),
      );
    } catch (e) {
      return AgySandboxResult.failure('Không kết nối được máy chủ: $e');
    }
  }

  @override
  Future<AgySandboxResult<List<AgySandboxAccount>>> listAccounts(
    String serverAddress,
  ) async {
    try {
      final (status, body) = await restRequest(
        serverAddress,
        'GET',
        '/api/agy/sandbox/accounts',
        timeout: _shortTimeout,
      );
      if (status == 200) {
        final rawItems = body['items'];
        final accounts = <AgySandboxAccount>[];
        if (rawItems is List) {
          for (final item in rawItems) {
            if (item is Map) {
              accounts.add(
                AgySandboxAccount.fromJson(Map<String, dynamic>.from(item)),
              );
            }
          }
        }
        return AgySandboxResult.success(accounts);
      }
      return AgySandboxResult.failure(
        _extractError(status, body, 'Không tải được danh sách tài khoản sandbox'),
      );
    } catch (e) {
      return AgySandboxResult.failure('Không kết nối được máy chủ: $e');
    }
  }

  @override
  Future<AgySandboxResult<AgySandboxAccount>> createAccount(
    String serverAddress,
    String label,
  ) async {
    try {
      final (status, body) = await restRequest(
        serverAddress,
        'POST',
        '/api/agy/sandbox/accounts',
        body: {'label': label},
        timeout: _writeTimeout,
      );
      if (status == 200) {
        return AgySandboxResult.success(AgySandboxAccount.fromJson(body));
      }
      return AgySandboxResult.failure(
        _extractError(status, body, 'Không tạo được tài khoản sandbox'),
      );
    } catch (e) {
      return AgySandboxResult.failure('Không kết nối được máy chủ: $e');
    }
  }

  @override
  Future<AgySandboxResult<AgySandboxAccount>> renameAccount(
    String serverAddress,
    String accountId,
    String label,
  ) async {
    final encodedId = Uri.encodeComponent(accountId);
    try {
      final (status, body) = await restRequest(
        serverAddress,
        'PATCH',
        '/api/agy/sandbox/accounts/$encodedId',
        body: {'label': label},
        timeout: _shortTimeout,
      );
      if (status == 200) {
        return AgySandboxResult.success(AgySandboxAccount.fromJson(body));
      }
      return AgySandboxResult.failure(
        _extractError(status, body, 'Không đổi tên được tài khoản sandbox'),
      );
    } catch (e) {
      return AgySandboxResult.failure('Không kết nối được máy chủ: $e');
    }
  }

  @override
  Future<AgySandboxResult<AgySandboxAccount>> setSharing(
    String serverAddress,
    String accountId, {
    bool? shareGit,
    bool? shareSsh,
  }) async {
    final payload = <String, dynamic>{
      'shareGit': ?shareGit,
      'shareSsh': ?shareSsh,
    };
    if (payload.isEmpty) {
      return AgySandboxResult.failure(
        'Chưa chọn tùy chọn chia sẻ git/ssh cần thay đổi',
      );
    }
    final encodedId = Uri.encodeComponent(accountId);
    try {
      final (status, body) = await restRequest(
        serverAddress,
        'PATCH',
        '/api/agy/sandbox/accounts/$encodedId',
        body: payload,
        timeout: _writeTimeout,
      );
      if (status == 200) {
        return AgySandboxResult.success(AgySandboxAccount.fromJson(body));
      }
      return AgySandboxResult.failure(
        _extractError(status, body, 'Không cập nhật được chia sẻ git/ssh'),
      );
    } catch (e) {
      return AgySandboxResult.failure('Không kết nối được máy chủ: $e');
    }
  }

  @override
  Future<AgySandboxResult<void>> deleteAccount(
    String serverAddress,
    String accountId,
  ) async {
    final encodedId = Uri.encodeComponent(accountId);
    try {
      final (status, body) = await restRequest(
        serverAddress,
        'DELETE',
        '/api/agy/sandbox/accounts/$encodedId',
        timeout: _writeTimeout,
      );
      if (status == 200) {
        return AgySandboxResult.success(null);
      }
      return AgySandboxResult.failure(
        _extractError(status, body, 'Không xóa được tài khoản sandbox'),
      );
    } catch (e) {
      return AgySandboxResult.failure('Không kết nối được máy chủ: $e');
    }
  }

  @override
  Future<AgyAuthState> fetchAuthStatus(
    String serverAddress,
    String accountId,
  ) =>
      _authRequest(
        serverAddress,
        'GET',
        '/api/agy/sandbox/accounts/${Uri.encodeComponent(accountId)}/auth/status',
        timeout: const Duration(seconds: 20),
        fallbackError: 'Không tải được trạng thái đăng nhập sandbox',
      );

  @override
  Future<AgyAuthState> startLogin(
    String serverAddress,
    String accountId,
  ) =>
      _authRequest(
        serverAddress,
        'POST',
        '/api/agy/sandbox/accounts/${Uri.encodeComponent(accountId)}/auth/login/start',
        timeout: _authTimeout,
        fallbackError: 'Không bắt đầu được đăng nhập sandbox',
      );

  @override
  Future<AgyAuthState> submitCode(
    String serverAddress,
    String accountId,
    String code,
  ) =>
      _authRequest(
        serverAddress,
        'POST',
        '/api/agy/sandbox/accounts/${Uri.encodeComponent(accountId)}/auth/login/submit',
        body: {'code': code},
        timeout: _authTimeout,
        fallbackError: 'Không gửi được mã xác thực',
      );

  @override
  Future<AgyAuthState> cancelLogin(
    String serverAddress,
    String accountId,
  ) =>
      _authRequest(
        serverAddress,
        'POST',
        '/api/agy/sandbox/accounts/${Uri.encodeComponent(accountId)}/auth/login/cancel',
        timeout: _writeTimeout,
        fallbackError: 'Không hủy được phiên đăng nhập',
      );

  @override
  Future<AgyAuthState> logout(
    String serverAddress,
    String accountId,
  ) =>
      _authRequest(
        serverAddress,
        'POST',
        '/api/agy/sandbox/accounts/${Uri.encodeComponent(accountId)}/auth/logout',
        timeout: const Duration(seconds: 60),
        fallbackError: 'Không đăng xuất được tài khoản sandbox',
      );

  @override
  Future<QuotaReport?> fetchQuota(
    String serverAddress,
    String accountId,
  ) async {
    final encodedId = Uri.encodeQueryComponent(accountId);
    final map = await restGetJson(
      serverAddress,
      '/api/quota/agy?accountId=$encodedId',
      timeout: _quotaTimeout,
    );
    if (map == null) return null;
    return QuotaReport.fromJson(kQuotaProviderAgy, map);
  }

  Future<AgyAuthState> _authRequest(
    String serverAddress,
    String method,
    String path, {
    Map<String, dynamic>? body,
    required Duration timeout,
    required String fallbackError,
  }) async {
    try {
      final (status, json) = await restRequest(
        serverAddress,
        method,
        path,
        body: body,
        timeout: timeout,
      );
      if (status == 200) {
        return AgyAuthState.fromJson(json);
      }
      return AgyAuthState.failure(_extractError(status, json, fallbackError));
    } catch (e) {
      return AgyAuthState.failure('Không kết nối được máy chủ: $e');
    }
  }

  static String _extractError(
    int status,
    Map<String, dynamic> body,
    String fallback,
  ) {
    final err = body['error'];
    if (err is String && err.trim().isNotEmpty) {
      return err.trim();
    }
    return '$fallback (HTTP $status)';
  }
}
