import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/features/zalobot/domain/zalobot_entities.dart';
import 'package:muop_agent/features/zalobot/domain/zalobot_repository.dart';

/// Đổi phản hồi HTTP của máy chủ thành trạng thái. Lỗi HTTP (kể cả 404 khi máy chủ chưa có API mới)
/// phải hiện thông báo rõ, không được coi là thành công hay im lặng.
ZaloBotState zaloBotStateFromReply(int status, Map<String, dynamic> json) {
  if (status < 200 || status >= 300) {
    final detail = '${json['error'] ?? ''}'.trim();
    if (status == 404) {
      return ZaloBotState.failure(
        'Máy chủ chưa có API này (HTTP 404). Hãy khởi động lại máy chủ để áp dụng bản mới.',
      );
    }
    return ZaloBotState.failure(
      detail.isNotEmpty ? detail : 'Máy chủ trả lỗi HTTP $status.',
    );
  }
  final state = ZaloBotState.fromJson(json);
  if (!state.ok && state.error.isEmpty) {
    return ZaloBotState.failure('Máy chủ không xác nhận yêu cầu. Thử lại sau.');
  }
  return state;
}

class ZaloBotRepositoryImpl implements ZaloBotRepository {
  ZaloBotRepositoryImpl();

  /// setWebhook gọi Zalo qua server: có thể chậm tới 30 giây
  static const _webhookTimeout = Duration(seconds: 60);

  Future<ZaloBotState> _send(
    String address,
    String method,
    String path, {
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    try {
      final (status, json) = await restRequest(
        address,
        method,
        path,
        body: body,
        timeout: timeout,
      );
      return zaloBotStateFromReply(status, json);
    } catch (e) {
      return ZaloBotState.failure('Không gọi được server: $e');
    }
  }

  @override
  Future<ZaloBotState> fetchState(String address) =>
      _send(address, 'GET', '/api/zalobot/state');

  @override
  Future<ZaloBotState> saveConfig(
    String address, {
    required String token,
    required String url,
    required String model,
  }) => _send(
    address,
    'POST',
    '/api/zalobot/config',
    body: {'token': token, 'url': url, 'model': model},
  );

  @override
  Future<ZaloBotState> refreshBot(String address) => _send(
    address,
    'POST',
    '/api/zalobot/bot/refresh',
    timeout: const Duration(seconds: 20),
  );

  @override
  Future<ZaloBotState> setWebhook(
    String address, {
    required String url,
    required String secret,
  }) => _send(
    address,
    'POST',
    '/api/zalobot/webhook/set',
    body: {'url': url, 'secret': secret},
    timeout: _webhookTimeout,
  );

  @override
  Future<ZaloBotState> setUserAllowed(
    String address, {
    required String userId,
    required bool allowed,
  }) => _send(
    address,
    'POST',
    '/api/zalobot/users/allow',
    body: {'userId': userId, 'allowed': allowed},
  );
}
