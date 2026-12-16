/// Chế độ quyền dùng tool của một provider.
///
/// `fullAccess` = toàn quyền (không hỏi từng tool). `editable` = app đổi được ở đây.
/// Với agy, quyền là preset toàn cục của hub (dùng chung với Antigravity IDE) nên chỉ đọc.
class PermissionModeState {
  const PermissionModeState({required this.fullAccess, required this.editable});

  final bool fullAccess;
  final bool editable;
}

abstract class PermissionModeRepository {
  /// Đọc chế độ của [provider] (`claude` hoặc `agy`). Trả `null` khi không đọc được.
  Future<PermissionModeState?> fetch({
    required String address,
    required String provider,
  });

  /// Lưu chế độ cho [provider]. Trả `null` khi máy chủ đã lưu, hoặc thông báo lỗi.
  Future<String?> save({
    required String address,
    required String provider,
    required bool fullAccess,
  });
}
