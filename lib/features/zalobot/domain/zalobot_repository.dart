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

  /// Lưu URL và secret rồi gọi setWebhook trên Zalo
  Future<ZaloBotState> setWebhook(
    String address, {
    required String url,
    required String secret,
  });

  /// Chọn user trong nhóm nhận xử lý prompt (rỗng = bỏ chọn)
  Future<ZaloBotState> selectUser(
    String address, {
    required String chatId,
    required String userId,
  });
}
