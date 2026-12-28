import 'dart:async';

import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/accounts_common/domain/cli_sandbox_entities.dart';
import 'package:muop_agent/features/claude_auth/domain/claude_auth_entities.dart';
import 'package:muop_agent/features/claude_auth/domain/claude_auth_repository.dart';

class ClaudeAuthRepositoryImpl implements ClaudeSandboxAuthRepository {
  ClaudeAuthRepositoryImpl(this._gateway);

  final SocketTransport _gateway;

  static const _commandTimeout = Duration(seconds: 150);

  /// Chỉ trạng thái của tài khoản chính Main: sự kiện của tài khoản sandbox (có `accountId`)
  /// không được làm đổi trạng thái Main.
  @override
  Stream<ClaudeAuthState> get updates => updatesFor('');

  @override
  Stream<ClaudeAuthState> updatesFor(String accountId) {
    final wanted = normalizeCliAccountId(accountId);
    return _allUpdates.where((s) => s.accountId == wanted);
  }

  @override
  Stream<ClaudeAuthState> get sandboxUpdates =>
      _allUpdates.where((s) => !s.isMain);

  Stream<ClaudeAuthState> get _allUpdates => _gateway
      .on('claude:auth:update')
      .map(_tryParse)
      .where((s) => s != null)
      .cast<ClaudeAuthState>();

  @override
  Future<ClaudeAuthState> fetchStatus() => fetchStatusFor('');

  @override
  Future<ClaudeAuthState> logout() => logoutFor('');

  @override
  Future<ClaudeAuthState> startLogin() => startLoginFor('');

  @override
  Future<ClaudeAuthState> submitCode(String code) => submitCodeFor('', code);

  @override
  Future<ClaudeAuthState> cancelLogin() => cancelLoginFor('');

  @override
  Future<ClaudeAuthState> fetchStatusFor(String accountId) =>
      _command('claude:auth:status', accountId);

  @override
  Future<ClaudeAuthState> logoutFor(String accountId) =>
      _command('claude:auth:logout', accountId);

  @override
  Future<ClaudeAuthState> startLoginFor(String accountId) =>
      _command('claude:auth:start', accountId);

  @override
  Future<ClaudeAuthState> submitCodeFor(String accountId, String code) =>
      _command('claude:auth:submit', accountId, {'code': code});

  @override
  Future<ClaudeAuthState> cancelLoginFor(String accountId) =>
      _command('claude:auth:cancel', accountId);

  /// Payload gửi kèm lệnh: tài khoản chính Main không có `accountId` (đúng như hành vi cũ).
  static Map<String, dynamic> payloadFor(
    String accountId, [
    Map<String, dynamic>? extra,
  ]) {
    final id = normalizeCliAccountId(accountId);
    return {...?extra, if (id.isNotEmpty) 'accountId': id};
  }

  Future<ClaudeAuthState> _command(
    String event,
    String accountId, [
    Map<String, dynamic>? extra,
  ]) async {
    final id = normalizeCliAccountId(accountId);
    try {
      final ack = await _gateway
          .emitWithAck(event, payloadFor(id, extra))
          .timeout(_commandTimeout);
      return _tryParse(ack) ??
          ClaudeAuthState.failure(
            'Phản hồi không hợp lệ từ server',
            accountId: id,
          );
    } catch (e) {
      return ClaudeAuthState.failure(
        'Không gọi được server: $e',
        accountId: id,
      );
    }
  }

  static ClaudeAuthState? _tryParse(dynamic raw) {
    final map = cliEventMap(raw);
    return map == null ? null : ClaudeAuthState.fromJson(map);
  }
}
