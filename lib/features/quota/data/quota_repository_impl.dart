import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_repository.dart';

/// Đọc quota agy từ hub (hoặc codex qua app-server, lần đầu có thể chờ)
const Duration _quotaTimeout = Duration(seconds: 120);

class QuotaRepositoryImpl implements QuotaRepository {
  @override
  Future<QuotaSnapshot?> fetchAll(String address) async {
    final map = await restGetJson(address, '/api/quota', timeout: _quotaTimeout);
    if (map == null) return null;
    return QuotaSnapshot.fromJson(map);
  }

  @override
  Future<QuotaReport?> fetchProvider(String address, String provider) async {
    final map = await restGetJson(address, '/api/quota/$provider', timeout: _quotaTimeout);
    if (map == null) return null;
    return QuotaReport.fromJson(provider, map);
  }
}
