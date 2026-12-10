import 'package:muop_agent/features/fsmount/domain/fsmount_entities.dart';

/// Mount thủ công project: xem và bật/tắt mount trên máy này (`/api/fsmount/*`) và trên máy phụ qua
/// cầu nối (`/api/bridge/fsmount*`). Presentation chỉ phụ thuộc interface này.
abstract class FsmountRepository {
  /// Các điểm mount trên máy đang kết nối
  Future<MountListResult> listLocal(String address);

  /// Gỡ điểm mount trên máy đang kết nối
  Future<MountActionResult> unmountLocal(
    String address, {
    required String mountPoint,
  });

  /// Mount của project trên máy phụ (qua cầu nối): các mount do máy này là máy gốc
  Future<MountListResult> listPeer(String address);

  /// Mount project này lên máy phụ
  Future<MountActionResult> mountPeer(
    String address, {
    required String projectPath,
  });

  /// Gỡ mount của project này trên máy phụ
  Future<MountActionResult> unmountPeer(
    String address, {
    required String projectPath,
  });

  /// Báo có thay đổi mount trên máy đang kết nối (`fsmount:update`); client đọc lại danh sách
  Stream<void> get changes;
}
