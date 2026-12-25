import 'dart:convert';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/features/context_usage/domain/context_usage.dart';

/// Lấy phân rã context của conversation từ máy chủ.
abstract class ContextUsageRepository {
  /// Không ném lỗi: lỗi mạng hoặc phản hồi hỏng trả [ContextUsage] có `ok == false` và `error` tiếng Việt.
  /// [refresh] bỏ qua bộ nhớ đệm của máy chủ.
  Future<ContextUsage> fetch({
    required String address,
    required String conversationId,
    bool refresh = false,
  });
}

/// URL của `GET /api/session/context`. Phải nối chuỗi sau địa chỉ gốc (không dùng `Uri.replace(path:)`):
/// qua Proxy địa chỉ có tiền tố (ví dụ `https://host/proxy`), `replace(path:)` sẽ xóa tiền tố đó
/// và yêu cầu không còn tới được máy chủ local.
Uri contextUsageUri(
  String address,
  String conversationId, {
  bool refresh = false,
}) {
  return Uri.parse('${normalizeBaseUrl(address)}/api/session/context').replace(
    queryParameters: {'id': conversationId, if (refresh) 'refresh': 'true'},
  );
}

class HttpContextUsageRepository implements ContextUsageRepository {
  const HttpContextUsageRepository();

  @override
  Future<ContextUsage> fetch({
    required String address,
    required String conversationId,
    bool refresh = false,
  }) async {
    final uri = contextUsageUri(address, conversationId, refresh: refresh);
    try {
      // Claude phải nạp lại conversation bằng CLI (~2 giây), nên cho thời gian rộng
      final reply = await httpRequest(
        'GET',
        uri,
        timeout: const Duration(seconds: 45),
      );
      if (reply.status != 200) {
        return ContextUsage.failure(
          conversationId,
          'Máy chủ trả lỗi ${reply.status}',
        );
      }
      final json = jsonDecode(reply.text);
      if (json is! Map<String, dynamic>) {
        return ContextUsage.failure(
          conversationId,
          'Máy chủ trả dữ liệu không đúng định dạng',
        );
      }
      return ContextUsage.fromJson(json);
    } catch (_) {
      return ContextUsage.failure(
        conversationId,
        'Không kết nối được máy chủ để lấy dữ liệu context',
      );
    }
  }
}
