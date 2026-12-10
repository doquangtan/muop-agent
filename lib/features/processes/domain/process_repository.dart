import 'package:muop_agent/features/processes/domain/process_entities.dart';

/// Interface (domain) của task manager. Presentation chỉ phụ thuộc interface này.
abstract class ProcessRepository {
  /// Danh sách tiến trình hiện tại của máy (dùng để tải lần đầu và đối soát sau mỗi thao tác)
  Future<ProcessSnapshotResult> fetchSnapshot(String address, {required int hostId});

  /// Ảnh chụp đẩy về khi đang xem máy (`process:update`). Nghe luồng này thì server bắt đầu chụp;
  /// hủy đăng ký thì server ngừng khi không còn người xem.
  Stream<ProcessSnapshotResult> watchProcesses(int hostId);

  /// Gửi tín hiệu `TERM` hoặc `KILL` tới tiến trình. Mật khẩu (nếu có) chỉ dùng cho sudo của lần này.
  Future<ProcessKillResult> killProcess(
    String address, {
    required int hostId,
    required int pid,
    required String signal,
    String password = '',
  });
}
