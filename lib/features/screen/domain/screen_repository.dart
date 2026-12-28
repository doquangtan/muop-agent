import 'package:muop_agent/features/desktop/domain/desktop_entities.dart';
import 'package:muop_agent/features/screen/domain/screen_entities.dart';

/// Interface (domain) của luồng màn hình và điều khiển từ xa. Presentation chỉ phụ thuộc interface này.
abstract class ScreenRepository {
  /// Trạng thái hiện tại (rỗng trước khi nhận được sự kiện đầu tiên)
  ScreenStatus get current;

  /// Trạng thái bật/tắt quay màn hình trên server
  Stream<ScreenStatus> get statusStream;

  /// Server xác nhận kết nối hiện tại đến từ máy khác (`null` khi chưa nhận được)
  bool? get isRemoteClient;

  /// Luồng cập nhật xác nhận máy từ xa của server (`screen:remote-info`)
  Stream<bool> get remoteClientStream;

  /// Hỏi server trạng thái hiện tại (dùng khi mở màn hình, vì sự kiện chỉ phát khi có thay đổi)
  void refresh();

  /// Danh sách IP cục bộ của máy đang chạy app (trống trên web)
  Future<List<String>> localIpAddresses();

  /// Các khung hình mới của luồng (toàn khung JPEG, dùng cho Web hoặc máy chủ cũ).
  Stream<ScreenFrame> watchFrames();

  /// Luồng 1080p cập nhật từng ô bẩn (`GET /api/screen/tiles`), tự lùi sang `watchFrames()` nếu cần.
  Stream<ScreenTileUpdate> watchTileStream();

  /// Gửi sự kiện chuột / bàn phím tới máy chủ (`screen:input`)
  void sendInput(RemoteInputEvent event);

  /// Yêu cầu máy chủ bật quyền điều khiển từ xa (và đối soát lại trạng thái thật từ máy chủ)
  Future<ScreenStatus> enableControl();

  /// Chuyển màn hình đang stream sang chỉ số [index] và đối soát trạng thái thật từ máy chủ
  Future<ScreenStatus> selectScreen(int index);

  /// Danh sách cửa sổ có thể quay riêng (`GET /api/screen/windows`)
  Future<ScreenWindowList> fetchWindows();

  /// Chuyển sang quay riêng cửa sổ [id] và đối soát trạng thái thật từ máy chủ
  Future<ScreenStatus> selectWindow(int id);

  /// Dừng quay màn hình hoặc hủy hộp thoại chờ xác nhận đang mở trên máy chủ
  Future<ScreenStatus> stopScreen();

  /// Đối soát trạng thái màn hình trực tiếp từ REST (`GET /api/screen/status`)
  Future<ScreenStatus> fetchStatus();

  /// Xin cấp phép dùng chuột trên máy chủ (`POST /api/screen/authorize-pointer`, chờ hộp thoại tối đa 60s)
  Future<PointerAuthResult> authorizePointer({String reason = ''}) async =>
      const PointerAuthResult(ok: true, policy: PointerPolicy.allow);

  /// Luồng báo sự kiện chuột bị chặn theo chính sách trên máy chủ (`screen:input-blocked`)
  Stream<PointerBlockedEvent> get inputBlockedStream => const Stream.empty();

  /// Địa chỉ trang xem cho app: giữ cổng server báo, nhưng lấy host từ địa chỉ server đang kết nối.
  String viewerUrl(String serverViewerUrl);
}

/// Giao diện bổ sung cho gửi lô sự kiện đầu vào nhạy cảm qua socket `screen:secret-input` (có ack).
/// Tách riêng để không phá vỡ các fake chỉ `implements ScreenRepository`.
abstract interface class ScreenSecretInputRepository
    implements ScreenRepository {
  /// Gửi tuần tự lô sự kiện bàn phím qua socket `screen:secret-input` (có ack)
  /// rồi đối soát lại trạng thái thật từ máy chủ (`GET /api/screen/status`).
  /// Tham số [secret] được giữ lại để tương thích ngược với caller hiện có và không gửi qua REST nữa.
  Future<ScreenStatus> sendSecretInput(
    List<Map<String, dynamic>> events, {
    bool secret = true,
  });
}

/// Tiện ích gọi `sendSecretInput` qua giao diện [ScreenRepository] hiện có.
extension ScreenRepositorySecretInputExtension on ScreenRepository {
  /// Gửi lô sự kiện bàn phím nhạy cảm qua socket `screen:secret-input` (có ack).
  Future<ScreenStatus> sendSecretInput(
    List<Map<String, dynamic>> events, {
    bool secret = true,
  }) {
    if (this case final ScreenSecretInputRepository target) {
      return target.sendSecretInput(events, secret: secret);
    }
    throw StateError('Máy chủ hiện tại không hỗ trợ gửi mã mở khóa.');
  }
}
