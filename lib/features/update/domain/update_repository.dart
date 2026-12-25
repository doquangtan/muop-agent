import 'package:muop_agent/features/update/domain/update_entities.dart';

/// Interface (domain) quản lý cập nhật OTA của máy chủ và đồng bộ trạng thái thời gian thực.
/// Dùng chung cho cả `UpdateBanner` ở sidebar và `UpdateSection` trong Cài đặt -> Máy chủ.
abstract class UpdateRepository {
  /// Trạng thái gần nhất đã được máy chủ xác nhận cho [serverAddress] (null nếu chưa tải).
  UpdateStatus? statusFor(String serverAddress);

  /// Luồng trạng thái cập nhật thời gian thực từ socket `update:status` và kết quả REST.
  Stream<UpdateStatus> get statusStream;

  /// Kết nối Socket.IO tới máy chủ hiện tại có đang sống hay không.
  bool get isSocketConnected;

  /// Luồng thay đổi kết nối Socket.IO (`true` khi nối lại, `false` khi mất kết nối).
  Stream<bool> get socketConnectedStream;

  /// Đọc trạng thái cập nhật hiện tại (`GET /api/update/status`).
  Future<UpdateStatus> fetchStatus(String serverAddress);

  /// Yêu cầu máy chủ kiểm tra manifest mới (`POST /api/update/check`).
  Future<UpdateStatus> checkUpdate(String serverAddress);

  /// Yêu cầu máy chủ tải gói cập nhật (`POST /api/update/download`).
  Future<UpdateStatus> downloadUpdate(String serverAddress);

  /// Hủy tiến trình tải hoặc gói đang chờ cài (`POST /api/update/cancel`).
  Future<UpdateStatus> cancelUpdate(String serverAddress);

  /// Áp dụng bản cập nhật (`POST /api/update/apply`).
  Future<UpdateApplyResult> applyUpdate(
    String serverAddress, {
    String? password,
    bool savePassword = false,
    bool force = false,
  });

  /// Đọc cấu hình cập nhật (`GET /api/update/config`).
  Future<UpdateConfigResult> fetchConfig(String serverAddress);

  /// Lưu cấu hình cập nhật (`POST /api/update/config`).
  Future<UpdateConfigResult> saveConfig(
    String serverAddress,
    UpdateConfig config,
  );
}
