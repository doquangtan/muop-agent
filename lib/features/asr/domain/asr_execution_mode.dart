/// Chế độ thực thi nhận dạng giọng nói TinyASR:
/// - [local]: chạy trực tiếp trên thiết bị qua FFI + Isolate (Linux/Android/iOS/macOS).
/// - [server]: gửi âm thanh qua máy chủ Rust (mặc định bắt buộc trên Web).
enum AsrExecutionMode {
  local,
  server;

  static AsrExecutionMode? tryParse(String? raw) {
    final normalized = raw?.trim().toLowerCase();
    return switch (normalized) {
      'local' => AsrExecutionMode.local,
      'server' => AsrExecutionMode.server,
      _ => null,
    };
  }
}

/// Ngôn ngữ TinyASR mặc định.
const String kLocalAsrDefaultLanguage = 'vi';

/// Tần số mẫu chuẩn của TinyASR (16 kHz mono).
const int kLocalAsrSampleRate = 16000;

/// Đường dẫn gốc tải kho mô hình TinyASR chính thức trên HuggingFace.
const String kHfTinyAsrModelsBaseUrl =
    'https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models';

/// Tên tệp nén và tệp đã giải nén của bộ lọc giọng nói Silero VAD.
const String kLocalVadArchiveName = 'silero_vad.onnx.gz';
const String kLocalVadFileName = 'silero_vad.onnx';

/// Dung lượng ước lượng của gói nén Silero VAD (dùng khi chưa có Content-Length).
const int kLocalVadApproxBytes = 1850000;

/// Mô tả một gói ngôn ngữ TinyASR có thể tải về thiết bị.
class LocalAsrModelSpec {
  const LocalAsrModelSpec({
    required this.code,
    required this.label,
    required this.archiveName,
    required this.fileName,
    required this.sizeMb,
  });

  /// Mã ngôn ngữ truyền vào TinyASR (ví dụ `vi`, `en`).
  final String code;

  /// Nhãn hiển thị tiếng Việt.
  final String label;

  /// Tên tệp `.tzf.gz` trên HuggingFace.
  final String archiveName;

  /// Tên tệp `.tzf` sau khi giải nén trên đĩa (và trên `/api/asr/files/:name`).
  final String fileName;

  /// Dung lượng ước lượng của tệp nén (MB).
  final double sizeMb;

  /// Dung lượng ước lượng tính theo byte.
  int get approxBytes => (sizeMb * 1048576).round();
}

/// Danh mục 8 gói ngôn ngữ TinyASR khớp hoàn toàn với `server/src/asr/catalog.rs`.
const List<LocalAsrModelSpec> kLocalAsrModels = [
  LocalAsrModelSpec(
    code: 'vi',
    label: 'Tiếng Việt',
    archiveName: 'vi.tzf.gz',
    fileName: 'vi.tzf',
    sizeMb: 35.1,
  ),
  LocalAsrModelSpec(
    code: 'en',
    label: 'Tiếng Anh',
    archiveName: 'en-es-it-pt.tzf.gz',
    fileName: 'en-es-it-pt.tzf',
    sizeMb: 30.7,
  ),
  LocalAsrModelSpec(
    code: 'ja',
    label: 'Tiếng Nhật',
    archiveName: 'ja.tzf.gz',
    fileName: 'ja.tzf',
    sizeMb: 37.0,
  ),
  LocalAsrModelSpec(
    code: 'ko',
    label: 'Tiếng Hàn',
    archiveName: 'ko.tzf.gz',
    fileName: 'ko.tzf',
    sizeMb: 36.0,
  ),
  LocalAsrModelSpec(
    code: 'zh',
    label: 'Tiếng Trung',
    archiveName: 'zh.tzf.gz',
    fileName: 'zh.tzf',
    sizeMb: 35.5,
  ),
  LocalAsrModelSpec(
    code: 'fr',
    label: 'Tiếng Pháp',
    archiveName: 'fr-de.tzf.gz',
    fileName: 'fr-de.tzf',
    sizeMb: 30.8,
  ),
  LocalAsrModelSpec(
    code: 'de',
    label: 'Tiếng Đức',
    archiveName: 'fr-de.tzf.gz',
    fileName: 'fr-de.tzf',
    sizeMb: 30.8,
  ),
  LocalAsrModelSpec(
    code: 'ru',
    label: 'Tiếng Nga',
    archiveName: 'en-ru-uk.tzf.gz',
    fileName: 'en-ru-uk.tzf',
    sizeMb: 31.9,
  ),
];

/// Tìm thông tin gói mô hình theo mã ngôn ngữ (không phân biệt hoa/thường).
LocalAsrModelSpec? findLocalAsrModel(String code) {
  final normalized = code.trim().toLowerCase();
  if (normalized.isEmpty) return null;
  for (final spec in kLocalAsrModels) {
    if (spec.code == normalized) return spec;
  }
  return null;
}
