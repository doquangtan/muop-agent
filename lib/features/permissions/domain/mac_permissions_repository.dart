import 'package:muop_agent/features/permissions/domain/mac_permissions_entities.dart';

/// Quyền macOS của máy chủ: đọc trạng thái, yêu cầu quyền và mở trang Cài đặt.
abstract class MacPermissionsRepository {
  Future<MacPermissionsReport> fetchStatus(String address);

  /// Hiện hộp thoại hệ thống của quyền. Kết quả thật đối soát bằng [fetchStatus].
  Future<void> request(String address, String id);

  /// Mở đúng trang Quyền riêng tư trong Cài đặt hệ thống.
  Future<void> open(String address, String id);
}

/// Lỗi từ máy chủ, thông báo đã là tiếng Việt.
class MacPermissionsException implements Exception {
  const MacPermissionsException(this.message);

  final String message;

  @override
  String toString() => message;
}
