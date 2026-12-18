import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/features/zalobot/domain/zalobot_entities.dart';
import 'package:muop_agent/features/zalobot/domain/zalobot_repository.dart';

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
      final (_, json) = await restRequest(
        address,
        method,
        path,
        body: body,
        timeout: timeout,
      );
      return ZaloBotState.fromJson(json);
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
  Future<ZaloBotState> selectUser(
    String address, {
    required String chatId,
    required String userId,
  }) => _send(
    address,
    'POST',
    '/api/zalobot/select',
    body: {'chatId': chatId, 'userId': userId},
  );
}
