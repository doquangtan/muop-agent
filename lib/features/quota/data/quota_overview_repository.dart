import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/features/quota/domain/quota_overview_entities.dart';

/// Lấy tổng quan quota (5h & tuần) của mọi CLI từ máy chủ.
abstract class QuotaOverviewRepository {
  /// Không ném lỗi: lỗi mạng hoặc phản hồi hỏng trả [CliQuotaOverview] có `ok == false` và `error` tiếng Việt.
  /// [refresh] bỏ qua bộ nhớ đệm của máy chủ (`?refresh=true`).
  Future<CliQuotaOverview> fetch({
    required String address,
    bool refresh = false,
  });
}

class HttpQuotaOverviewRepository implements QuotaOverviewRepository {
  const HttpQuotaOverviewRepository();

  static const Duration _timeout = Duration(seconds: 15);

  @override
  Future<CliQuotaOverview> fetch({
    required String address,
    bool refresh = false,
  }) async {
    final path = refresh
        ? '/api/quota/overview?refresh=true'
        : '/api/quota/overview';
    try {
      final json = await restGetJson(address, path, timeout: _timeout);
      if (json == null) {
        return CliQuotaOverview.error(
          'Không kết nối được máy chủ hoặc hết thời gian chờ tải quota',
        );
      }
      return CliQuotaOverview.fromJson(json);
    } catch (_) {
      return CliQuotaOverview.error(
        'Máy chủ trả dữ liệu quota không đúng định dạng',
      );
    }
  }
}
