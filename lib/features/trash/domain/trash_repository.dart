import 'package:muop_agent/core/network/server_action.dart';
import 'package:muop_agent/features/trash/domain/trash_entities.dart';

/// Thùng rác: đọc, khôi phục và xóa vĩnh viễn conversation/project đã ẩn.
abstract class TrashRepository {
  /// Danh sách thùng rác từ máy chủ. `null` khi không tải được.
  Future<TrashSnapshot?> fetchTrash(String address);

  /// Khôi phục. `kind` là `conversation` hoặc `project`.
  Future<ServerActionResult> restore({
    required String address,
    required String kind,
    required String id,
  });

  /// Xóa vĩnh viễn (xóa file thật trên máy chủ). `kind` là `conversation` hoặc `project`.
  Future<ServerActionResult> purge({
    required String address,
    required String kind,
    required String id,
  });

  /// Xóa vĩnh viễn mọi mục trong thùng rác (xóa file thật trên máy chủ). Có thể lâu, nên timeout dài hơn.
  Future<ServerActionResult> purgeAll({required String address});
}
