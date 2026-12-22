import 'dart:async';

import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/codex_auth/domain/codex_auth_entities.dart';

class CodexAuthRepositoryImpl implements CodexAuthRepository {
  CodexAuthRepositoryImpl(this._gateway);

  final SocketGateway _gateway;

  static const _commandTimeout = Duration(seconds: 60);
  static const _restTimeout = Duration(seconds: 15);

  @override
  Stream<CodexAuthState> get updates =>
      _gateway.on('codex:auth:update').map(_parse);

  @override
  Future<CodexAuthState> fetchStatus() => _command('codex:auth:status');

  @override
  Future<CodexAuthState?> fetchStatusRest(String serverAddress) async {
    try {
      final map = await restGetJson(
        serverAddress,
        '/api/codex/auth/status',
        timeout: _restTimeout,
      );
      if (map == null) return null;
      return CodexAuthState.fromJson(map);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<CodexAuthState> startLogin() => _command('codex:auth:start');

  @override
  Future<CodexAuthState> cancelLogin() => _command('codex:auth:cancel');

  @override
  Future<CodexAuthState> logout() => _command('codex:auth:logout');

  Future<CodexAuthState> _command(
    String event, [
    Map<String, dynamic>? data,
  ]) async {
    try {
      final ack = await _gateway
          .emitWithAck(event, data ?? <String, dynamic>{})
          .timeout(_commandTimeout);
      return _parse(ack);
    } catch (e) {
      return CodexAuthState.failure('Không gọi được server: $e');
    }
  }

  static CodexAuthState _parse(dynamic raw) {
    final value = raw is List ? raw.first : raw;
    if (value is Map) {
      return CodexAuthState.fromJson(Map<String, dynamic>.from(value));
    }
    return CodexAuthState.failure('Phản hồi không hợp lệ từ server');
  }
}
