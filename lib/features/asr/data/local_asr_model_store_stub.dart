import 'package:muop_agent/core/storage/local_config_store.dart';
import 'package:muop_agent/features/asr/data/local_asr_model_store.dart';
import 'package:muop_agent/features/asr/domain/asr_entities.dart';
import 'package:muop_agent/features/asr/domain/asr_execution_mode.dart';

/// Factory tạo bản stub cho nền tảng Web (không dùng `dart:io` hay `path_provider`).
LocalAsrModelStore createLocalAsrModelStore() => const LocalAsrModelStoreStub();

/// Bản stub của [LocalAsrModelStore] cho nền tảng Web: không hỗ trợ chạy mô hình cục bộ,
/// luôn dùng chế độ [AsrExecutionMode.server].
class LocalAsrModelStoreStub implements LocalAsrModelStore {
  const LocalAsrModelStoreStub();

  @override
  bool get isSupported => false;

  @override
  Future<String> getModelsDirPath() async => '';

  @override
  Future<String> loadPreferredLanguage() async {
    final data = await LocalConfigStore.readJson(kLocalAsrPrefsFile);
    final raw = data['language'];
    if (raw is String) {
      final pack = findLocalAsrModel(raw);
      if (pack != null) return pack.code;
    }
    return kLocalAsrDefaultLanguage;
  }

  @override
  Future<void> savePreferredLanguage(String code) async {
    final pack = findLocalAsrModel(code);
    if (pack == null) {
      throw ArgumentError.value(
        code,
        'code',
        'Ngôn ngữ TinyASR không được hỗ trợ',
      );
    }
    final existing = await LocalConfigStore.readJson(kLocalAsrPrefsFile);
    await LocalConfigStore.writeJson(kLocalAsrPrefsFile, <String, dynamic>{
      ...existing,
      'language': pack.code,
    });
  }

  @override
  Future<AsrExecutionMode?> loadPreferredMode() async =>
      AsrExecutionMode.server;

  @override
  Future<void> savePreferredMode(AsrExecutionMode mode) async {
    final existing = await LocalConfigStore.readJson(kLocalAsrPrefsFile);
    await LocalConfigStore.writeJson(kLocalAsrPrefsFile, <String, dynamic>{
      ...existing,
      'mode': AsrExecutionMode.server.name,
    });
  }

  @override
  Future<AsrStatus> buildStatus({
    required bool downloading,
    String downloadLanguage = '',
    String downloadStage = '',
    double downloadProgress = 0.0,
    int downloadedBytes = 0,
    int totalBytes = 0,
    String error = '',
  }) async {
    final lang = await loadPreferredLanguage();
    final pack = findLocalAsrModel(lang) ?? kLocalAsrModels.first;
    final models = <AsrModelInfo>[
      for (final spec in kLocalAsrModels)
        AsrModelInfo(
          code: spec.code,
          label: spec.label,
          fileName: spec.fileName,
          sizeMb: spec.sizeMb,
          installed: false,
        ),
    ];
    return AsrStatus(
      language: pack.code,
      languageLabel: pack.label,
      ready: false,
      vadInstalled: false,
      downloading: false,
      downloadLanguage: downloadLanguage,
      downloadStage: downloadStage,
      downloadProgress: 0.0,
      downloadedBytes: downloadedBytes,
      totalBytes: totalBytes,
      error: error,
      sampleRate: kLocalAsrSampleRate,
      models: models,
    );
  }

  @override
  Future<({String asrPath, String vadPath})?> resolveInstalledPaths(
    String language,
  ) async => null;

  @override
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
  }) async {
    throw UnsupportedError('TinyASR cục bộ không hỗ trợ trên nền tảng Web.');
  }
}
