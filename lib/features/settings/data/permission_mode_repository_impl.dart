import 'dart:convert';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/features/settings/domain/permission_mode_repository.dart';

/// Đọc và lưu chế độ quyền qua `GET/POST /api/settings/permission`.
class PermissionModeRepositoryImpl implements PermissionModeRepository {
  const PermissionModeRepositoryImpl();

  @override
  Future<PermissionModeState?> fetch({
    required String address,
    required String provider,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'GET',
        Uri.parse('$baseUrl/api/settings/permission?provider=$provider'),
        timeout: const Duration(seconds: 12),
      );
      if (reply.status != 200) return null;
      final body = jsonDecode(reply.text);
      if (body is! Map || body['ok'] != true) return null;
      return PermissionModeState(
        fullAccess: body['mode'] == 'full',
        editable: body['editable'] == true,
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<String?> save({
    required String address,
    required String provider,
    required bool fullAccess,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'POST',
        Uri.parse('$baseUrl/api/settings/permission'),
        json: {'provider': provider, 'mode': fullAccess ? 'full' : 'ask'},
        timeout: const Duration(seconds: 8),
      );
      final body = reply.text.isEmpty ? null : jsonDecode(reply.text);
      if (reply.status == 200 && body is Map && body['ok'] == true) {
        return null;
      }
      final error = body is Map ? '${body['error'] ?? ''}' : '';
      return error.isNotEmpty ? error : 'Không lưu được chế độ quyền';
    } catch (_) {
      return 'Không kết nối được máy chủ. Thử lại sau.';
    }
  }
}
