import 'package:muop_agent/features/telegram/domain/telegram_entities.dart';

/// Interface (domain) của feature Telegram Bot. Presentation chỉ phụ thuộc interface này.
abstract class TelegramBotRepository {
  Future<TelegramBotState> fetchState(String address);

  /// Lưu token (rỗng = giữ token đã lưu), URL và model
  Future<TelegramBotState> saveConfig(
    String address, {
    required String token,
    required String url,
    required String model,
  });

  /// Gọi `getMe` bằng BOT_TOKEN đã lưu và lưu thông tin bot (tên, tài khoản) trên máy chủ
  Future<TelegramBotState> refreshBot(String address);

  /// Lưu URL và secret rồi đặt webhook trên Telegram
  Future<TelegramBotState> setWebhook(
    String address, {
    required String url,
    required String secret,
  });

  /// Cho phép hoặc tắt quyền tương tác của một người dùng với bot
  Future<TelegramBotState> setUserAllowed(
    String address, {
    required String userId,
    required bool allowed,
  });
}
