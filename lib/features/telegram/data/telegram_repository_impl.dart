import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/features/telegram/domain/telegram_entities.dart';
import 'package:muop_agent/features/telegram/domain/telegram_repository.dart';

/// Đọc phản hồi của máy chủ. Mọi phản hồi không phải 2xx, hoặc `ok: false` không kèm lý do, đều là lỗi:
/// tuyệt đối không coi là thành công (máy chủ cũ chưa có API Telegram trả 404 với thân rỗng).
TelegramBotState telegramStateFromReply(int status, Map<String, dynamic> json) {
  if (status < 200 || status >= 300) {
    final detail = '${json['error'] ?? json['description'] ?? ''}'.trim();
    if (status == 404) {
      return TelegramBotState.failure(
        'Máy chủ chưa có API Telegram (HTTP 404). Hãy khởi động lại máy chủ để áp dụng bản mới, rồi lưu lại.',
      );
    }
    return TelegramBotState.failure(
      detail.isNotEmpty ? detail : 'Máy chủ trả lỗi HTTP $status.',
    );
  }
  final state = TelegramBotState.fromJson(json);
  if (!state.ok && state.error.isEmpty) {
    return TelegramBotState.failure('Máy chủ không xác nhận yêu cầu. Thử lại sau.');
  }
  return state;
}

class TelegramBotRepositoryImpl implements TelegramBotRepository {
  TelegramBotRepositoryImpl();

  /// setWebhook gọi Telegram qua server (getMe, setWebhook, getWebhookInfo): có thể chậm
  static const _webhookTimeout = Duration(seconds: 60);

  Future<TelegramBotState> _send(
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
      return telegramStateFromReply(status, json);
    } catch (e) {
      return TelegramBotState.failure('Không gọi được server: $e');
    }
  }

  @override
  Future<TelegramBotState> fetchState(String address) =>
      _send(address, 'GET', '/api/telegram/state');

  @override
  Future<TelegramBotState> saveConfig(
    String address, {
    required String token,
    required String url,
    required String model,
  }) => _send(
    address,
    'POST',
    '/api/telegram/config',
    body: {'token': token, 'url': url, 'model': model},
  );

  @override
  Future<TelegramBotState> refreshBot(String address) => _send(
    address,
    'POST',
    '/api/telegram/bot/refresh',
    timeout: const Duration(seconds: 20),
  );

  @override
  Future<TelegramBotState> setWebhook(
    String address, {
    required String url,
    required String secret,
  }) => _send(
    address,
    'POST',
    '/api/telegram/webhook/set',
    body: {'url': url, 'secret': secret},
    timeout: _webhookTimeout,
  );

  @override
  Future<TelegramBotState> setUserAllowed(
    String address, {
    required String userId,
    required bool allowed,
  }) => _send(
    address,
    'POST',
    '/api/telegram/users/allow',
    body: {'userId': userId, 'allowed': allowed},
  );
}
