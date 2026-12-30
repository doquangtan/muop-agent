import 'package:muop_agent/features/asr/data/local_asr_model_store_stub.dart'
    if (dart.library.io) 'package:muop_agent/features/asr/data/local_asr_model_store_io.dart'
    as impl;
import 'package:muop_agent/features/asr/domain/asr_entities.dart';
import 'package:muop_agent/features/asr/domain/asr_execution_mode.dart';

/// Tên tệp cấu hình bền vững của TinyASR cục bộ lưu qua `LocalConfigStore`.
const String kLocalAsrPrefsFile = 'asr_local_prefs.json';

/// Kho quản lý tệp mô hình TinyASR cục bộ và cấu hình chế độ Local/Server trên thiết bị.
/// Tự chọn bản IO trên native (Linux/Android/iOS/macOS/Windows) và bản stub sạch trên Web.
abstract class LocalAsrModelStore {
  factory LocalAsrModelStore() => impl.createLocalAsrModelStore();

  /// `true` trên nền tảng có hệ thống tệp cục bộ (dart:io), `false` trên Web.
  bool get isSupported;

  /// Trả về đường dẫn thư mục chứa các tệp mô hình TinyASR cục bộ của ứng dụng.
  Future<String> getModelsDirPath();

  /// Đọc mã ngôn ngữ ưa thích cho TinyASR cục bộ (mặc định `'vi'`).
  Future<String> loadPreferredLanguage();

  /// Lưu mã ngôn ngữ ưa thích cho TinyASR cục bộ bền vững qua `LocalConfigStore`.
  Future<void> savePreferredLanguage(String code);

  /// Đọc chế độ thực thi ưa thích (`local` / `server`), hoặc `null` nếu chưa chọn trên native.
  /// Trên Web luôn trả về [AsrExecutionMode.server].
  Future<AsrExecutionMode?> loadPreferredMode();

  /// Lưu chế độ thực thi ưa thích bền vững qua `LocalConfigStore`.
  Future<void> savePreferredMode(AsrExecutionMode mode);

  /// Tạo [AsrStatus] cùng schema với máy chủ từ trạng thái tệp mô hình hiện có trên thiết bị.
  Future<AsrStatus> buildStatus({
    required bool downloading,
    String downloadLanguage = '',
    String downloadStage = '',
    double downloadProgress = 0.0,
    int downloadedBytes = 0,
    int totalBytes = 0,
    String error = '',
  });

  /// Trả về cặp đường dẫn `(asrPath, vadPath)` nếu cả tệp ngôn ngữ và Silero VAD đã cài hợp lệ.
  Future<({String asrPath, String vadPath})?> resolveInstalledPaths(
    String language,
  );

  /// Đảm bảo tệp `silero_vad.onnx` và tệp `.tzf` của [language] đã tồn tại trên thiết bị.
  /// Ưu tiên tải nhanh từ máy chủ LAN (`/api/asr/files/:name`) nếu có [serverAddress],
  /// sau đó dự phòng tải tệp `.gz` từ HuggingFace và giải nén nguyên tử.
  Future<void> ensureModelDownloaded({
    required String language,
    String serverAddress = '',
    required void Function(
      String stage,
      double progress,
      int downloadedBytes,
      int totalBytes,
    )
    onProgress,
  });
}
