import 'package:muop_agent/features/desktop/domain/desktop_entities.dart';

/// Interface (domain) điều khiển desktop không chiếm chuột (AT-SPI, XDG, MPRIS, chính sách chuột).
/// Mọi lời gọi nhận [serverAddress] để dùng được cho cả máy chủ chính lẫn máy cầu nối (Bridge peer).
abstract class DesktopRepository {
  /// Kiểm tra trạng thái trợ năng, khả năng hỗ trợ và chính sách chuột (`GET /api/desktop/status`).
  Future<DesktopStatus> fetchStatus(String serverAddress);

  /// Bật dịch vụ trợ năng AT-SPI trên máy chủ (`POST /api/desktop/a11y/enable`).
  Future<DesktopActionOutcome> enableA11y(String serverAddress);

  /// Danh sách ứng dụng và cửa sổ đang mở (`GET /api/desktop/apps`).
  Future<DesktopAppsResult> fetchApps(
    String serverAddress, {
    bool onlyWithWindows = true,
  });

  /// Đọc cây phần tử giao diện AT-SPI (`POST /api/desktop/tree`).
  Future<DesktopTreeResult> fetchTree(
    String serverAddress, {
    String? ref,
    String? app,
    String? window,
    int maxDepth = 4,
    int maxNodes = 200,
    bool interactiveOnly = true,
  });

  /// Tìm kiếm phần tử giao diện theo vai trò, tên hoặc nội dung (`POST /api/desktop/find`).
  Future<DesktopTreeResult> findNodes(
    String serverAddress, {
    String? app,
    String? window,
    String? role,
    String? name,
    String? nameContains,
    String? text,
    int limit = 30,
  });

  /// Thực thi hành động AT-SPI trên một phần tử (`POST /api/desktop/act`).
  Future<DesktopActResult> act(
    String serverAddress, {
    required String ref,
    required String action,
    Object? value,
  });

  /// Đọc hoặc chỉnh sửa văn bản của phần tử AT-SPI (`POST /api/desktop/text`).
  Future<DesktopTextResult> textOp(
    String serverAddress, {
    required String ref,
    required String op,
    String? text,
    int? position,
  });

  /// Mở ứng dụng desktop theo tên hoặc `.desktop` ID (`POST /api/desktop/launch`).
  Future<DesktopActionOutcome> launchApp(
    String serverAddress, {
    required String app,
    List<String> args = const [],
  });

  /// Mở đường dẫn hoặc URL bằng ứng dụng mặc định trên máy chủ (`POST /api/desktop/open`).
  Future<DesktopActionOutcome> openTarget(
    String serverAddress, {
    required String target,
  });

  /// Điều khiển hoặc xem trạng thái trình phát MPRIS (`POST /api/desktop/media`).
  Future<DesktopMediaResult> mediaOp(
    String serverAddress, {
    required String op,
    String? player,
  });

  /// Đọc chính sách dùng chuột hiện hành (`GET /api/desktop/policy`).
  Future<DesktopActionOutcome> fetchPolicy(String serverAddress);

  /// Lưu chính sách dùng chuột trên máy chủ (`POST /api/desktop/policy`).
  Future<DesktopActionOutcome> savePolicy(
    String serverAddress,
    PointerPolicy policy,
  );

  /// Luồng sự kiện đồng bộ chính sách chuột theo thời gian thực (`desktop:policy`).
  Stream<DesktopPolicyEvent> get policyEvents;
}
