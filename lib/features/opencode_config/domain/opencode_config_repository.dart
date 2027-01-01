import 'package:muop_agent/features/opencode_config/domain/opencode_config_entities.dart';

/// Giao tiếp cấu hình `~/.config/opencode/opencode.json` với Rust server qua REST và Socket.IO.
/// Flutter không bao giờ đọc ghi tệp trực tiếp.
abstract class OpencodeConfigRepository {
  /// Luồng sự kiện `opencode:config:update` từ máy chủ khi cấu hình thay đổi.
  Stream<void> get configUpdates;

  /// `GET /api/opencode/status`
  Future<OpencodeResult<OpencodeStatus>> fetchStatus(String serverAddress);

  /// `GET /api/opencode/config`
  Future<OpencodeResult<OpencodeConfigData>> fetchConfig(String serverAddress);

  /// `GET /api/opencode/models`
  Future<OpencodeResult<List<OpencodeModelEntry>>> fetchModels(
    String serverAddress,
  );

  /// `PUT /api/opencode/config` với thân `{config: ...}`
  Future<OpencodeResult<OpencodeConfigData>> saveConfig(
    String serverAddress,
    Map<String, dynamic> config,
  );

  /// `PUT /api/opencode/config` với thân `{raw: ...}`
  Future<OpencodeResult<OpencodeConfigData>> saveRawConfig(
    String serverAddress,
    String raw,
  );

  /// `POST /api/opencode/config/validate` với thân `{config: ...}` hoặc `{raw: ...}`
  Future<OpencodeResult<OpencodeValidationResult>> validateConfig(
    String serverAddress, {
    Map<String, dynamic>? config,
    String? raw,
  });
}
