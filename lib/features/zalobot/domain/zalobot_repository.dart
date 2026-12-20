import 'package:muop_agent/features/zalobot/domain/zalobot_entities.dart';

/// Interface (domain) của feature Zalo Bot. Presentation chỉ phụ thuộc interface này.
abstract class ZaloBotRepository {
  Future<ZaloBotState> fetchState(String address);

  /// Lưu token (rỗng = giữ token đã lưu), URL và model
  Future<ZaloBotState> saveConfig(
    String address, {
    required String token,
    required String url,
    required String model,
  });

  /// Gọi `getMe` bằng BOT_TOKEN đã lưu và lưu thông tin bot (tên, tài khoản) trên máy chủ
  Future<ZaloBotState> refreshBot(String address);

  /// Lưu URL và secret rồi gọi setWebhook trên Zalo
  Future<ZaloBotState> setWebhook(
    String address, {
    required String url,
    required String secret,
  });

  /// Bật hoặc tắt quyền tương tác của một người dùng với bot (áp dụng cho mọi chat của người đó)
  Future<ZaloBotState> setUserAllowed(
    String address, {
    required String userId,
    required bool allowed,
  });
}
