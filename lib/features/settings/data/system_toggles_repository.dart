import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/features/settings/domain/system_toggles_entities.dart';

/// Giao tiếp REST với `/api/server/system-toggles`.
abstract class SystemTogglesRepository {
  Future<SystemTogglesStatus> fetchStatus(String serverAddress);

  Future<SystemToggleActionResult> setToggle(
    String serverAddress, {
    required String id,
    required bool enabled,
    String? password,
    bool savePassword = false,
  });
}

/// Triển khai thuần REST của [SystemTogglesRepository] (không dùng `dart:io`).
class SystemTogglesRepositoryImpl implements SystemTogglesRepository {
  const SystemTogglesRepositoryImpl();

  static const _getTimeout = Duration(seconds: 10);
  static const _postTimeout = Duration(seconds: 60);
  static const _endpoint = '/api/server/system-toggles';

  @override
  Future<SystemTogglesStatus> fetchStatus(String serverAddress) async {
    final (status, body) = await restRequest(
      serverAddress,
      'GET',
      _endpoint,
      timeout: _getTimeout,
    );
    if (status < 200 || status >= 300 || body['ok'] == false) {
      throw SystemTogglesException(
        '${body['error'] ?? 'Máy chủ trả lỗi $status.'}',
      );
    }
    return SystemTogglesStatus.fromJson(body);
  }

  @override
  Future<SystemToggleActionResult> setToggle(
    String serverAddress, {
    required String id,
    required bool enabled,
    String? password,
    bool savePassword = false,
  }) async {
    final hasPassword = password != null && password.isNotEmpty;
    final payload = <String, dynamic>{
      'id': id,
      'enabled': enabled,
      if (hasPassword) 'password': password,
      if (hasPassword) 'savePassword': savePassword,
    };
    final (status, body) = await restRequest(
      serverAddress,
      'POST',
      _endpoint,
      body: payload,
      timeout: _postTimeout,
    );
    final result = SystemToggleActionResult.fromJson(body);
    if (status >= 400 &&
        !result.ok &&
        !result.needsPassword &&
        result.error == null) {
      return SystemToggleActionResult(
        ok: false,
        needsPassword: false,
        passwordKind: result.passwordKind,
        error: 'Máy chủ trả lỗi $status.',
        status: result.status,
      );
    }
    return result;
  }
}
