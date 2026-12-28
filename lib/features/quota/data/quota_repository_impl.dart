import 'dart:async';

import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/accounts_common/domain/cli_sandbox_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_repository.dart';

/// Đọc quota agy từ hub (hoặc codex qua app-server, lần đầu có thể chờ)
const Duration _quotaTimeout = Duration(seconds: 120);

/// Chữ ký hàm GET JSON (mặc định [restGetJson]); tách ra để test kiểm tra đường dẫn mà không cần mạng.
typedef QuotaJsonGetter = Future<Map<String, dynamic>?> Function(
  String address,
  String path, {
  Duration timeout,
});

class QuotaRepositoryImpl implements QuotaAccountRepository {
  QuotaRepositoryImpl({this._gateway, QuotaJsonGetter? getJson})
    : _getJson = getJson ?? restGetJson;

  final SocketTransport? _gateway;
  final QuotaJsonGetter _getJson;

  @override
  Stream<QuotaAccountUpdate> get accountUpdates {
    final gateway = _gateway;
    if (gateway == null) return const Stream.empty();
    return gateway
        .on('quotas:update')
        .map((raw) {
          final map = cliEventMap(raw);
          return map == null ? null : QuotaAccountUpdate.tryFromJson(map);
        })
        .where((u) => u != null)
        .cast<QuotaAccountUpdate>();
  }

  @override
  Future<QuotaSnapshot?> fetchAll(String address) async {
    final map = await _getJson(address, '/api/quota', timeout: _quotaTimeout);
    if (map == null) return null;
    return QuotaSnapshot.fromJson(map);
  }

  @override
  Future<QuotaReport?> fetchProvider(String address, String provider) =>
      fetchProviderForAccount(address, provider, '');

  @override
  Future<QuotaReport?> fetchProviderForAccount(
    String address,
    String provider,
    String accountId,
  ) async {
    final map = await _getJson(
      address,
      quotaProviderPath(provider, accountId: accountId),
      timeout: _quotaTimeout,
    );
    if (map == null) return null;
    return QuotaReport.fromJson(provider, map);
  }
}
