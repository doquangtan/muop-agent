import 'dart:async';

import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/accounts_common/domain/cli_sandbox_entities.dart';
import 'package:muop_agent/features/codex_auth/domain/codex_auth_entities.dart';

class CodexAuthRepositoryImpl implements CodexSandboxAuthRepository {
  CodexAuthRepositoryImpl(this._gateway);

  final SocketTransport _gateway;

  static const _commandTimeout = Duration(seconds: 60);
  static const _restTimeout = Duration(seconds: 15);

  /// Chỉ trạng thái của tài khoản chính Main: sự kiện của tài khoản sandbox (có `accountId`)
  /// không được làm đổi trạng thái Main.
  @override
  Stream<CodexAuthState> get updates => updatesFor('');

  @override
  Stream<CodexAuthState> updatesFor(String accountId) {
    final wanted = normalizeCliAccountId(accountId);
    return _allUpdates.where((s) => s.accountId == wanted);
  }

  @override
  Stream<CodexAuthState> get sandboxUpdates =>
      _allUpdates.where((s) => !s.isMain);

  Stream<CodexAuthState> get _allUpdates => _gateway
      .on('codex:auth:update')
      .map(_tryParse)
      .where((s) => s != null)
      .cast<CodexAuthState>();

  @override
  Future<CodexAuthState> fetchStatus() => fetchStatusFor('');

  @override
  Future<CodexAuthState> fetchStatusFor(String accountId) =>
      _command('codex:auth:status', accountId);

  @override
  Future<CodexAuthState?> fetchStatusRest(String serverAddress) =>
      fetchStatusRestFor(serverAddress, '');

  @override
  Future<CodexAuthState?> fetchStatusRestFor(
    String serverAddress,
    String accountId,
  ) async {
    try {
      final map = await restGetJson(
        serverAddress,
        statusPathFor(accountId),
        timeout: _restTimeout,
      );
      if (map == null) return null;
      return CodexAuthState.fromJson(map);
    } catch (_) {
      return null;
    }
  }

  /// Đường dẫn REST trạng thái: Main không có query, sandbox thêm `?accountId=`.
  static String statusPathFor(String accountId) {
    final id = normalizeCliAccountId(accountId);
    return id.isEmpty
        ? '/api/codex/auth/status'
        : '/api/codex/auth/status?accountId=${Uri.encodeQueryComponent(id)}';
  }

  @override
  Future<CodexAuthState> startLogin() => startLoginFor('');

  @override
  Future<CodexAuthState> startLoginFor(String accountId) =>
      _command('codex:auth:start', accountId);

  @override
  Future<CodexAuthState> cancelLogin() => cancelLoginFor('');

  @override
  Future<CodexAuthState> cancelLoginFor(String accountId) =>
      _command('codex:auth:cancel', accountId);

  @override
  Future<CodexAuthState> logout() => logoutFor('');

  @override
  Future<CodexAuthState> logoutFor(String accountId) =>
      _command('codex:auth:logout', accountId);

  /// Payload gửi kèm lệnh: tài khoản chính Main không có `accountId` (đúng như hành vi cũ).
  static Map<String, dynamic> payloadFor(String accountId) {
    final id = normalizeCliAccountId(accountId);
    return {if (id.isNotEmpty) 'accountId': id};
  }

  Future<CodexAuthState> _command(String event, String accountId) async {
    final id = normalizeCliAccountId(accountId);
    try {
      final ack = await _gateway
          .emitWithAck(event, payloadFor(id))
          .timeout(_commandTimeout);
      return _tryParse(ack) ??
          CodexAuthState.failure(
            'Phản hồi không hợp lệ từ server',
            accountId: id,
          );
    } catch (e) {
      return CodexAuthState.failure('Không gọi được server: $e', accountId: id);
    }
  }

  static CodexAuthState? _tryParse(dynamic raw) {
    final map = cliEventMap(raw);
    return map == null ? null : CodexAuthState.fromJson(map);
  }
}
