import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/features/permissions/domain/mac_permissions_entities.dart';
import 'package:muop_agent/features/permissions/domain/mac_permissions_repository.dart';

class MacPermissionsRepositoryImpl implements MacPermissionsRepository {
  const MacPermissionsRepositoryImpl();

  static const _timeout = Duration(seconds: 20);

  @override
  Future<MacPermissionsReport> fetchStatus(String address) async {
    final (status, body) = await restRequest(
      address,
      'GET',
      '/api/permissions/status',
      timeout: _timeout,
    );
    _ensureOk(status, body);
    return MacPermissionsReport.fromJson(body);
  }

  @override
  Future<void> request(String address, String id) =>
      _post(address, '/api/permissions/request', id);

  @override
  Future<void> open(String address, String id) =>
      _post(address, '/api/permissions/open', id);

  Future<void> _post(String address, String path, String id) async {
    final (status, body) = await restRequest(
      address,
      'POST',
      path,
      body: {'id': id},
      timeout: _timeout,
    );
    _ensureOk(status, body);
  }

  void _ensureOk(int status, Map<String, dynamic> body) {
    if (status >= 200 && status < 300 && body['ok'] != false) return;
    throw MacPermissionsException(
      '${body['error'] ?? 'Máy chủ trả lỗi $status'}',
    );
  }
}
