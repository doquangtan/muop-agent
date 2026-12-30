/// Thông tin một gói mô hình ngôn ngữ của TinyASR trên máy chủ.
class AsrModelInfo {
  const AsrModelInfo({
    required this.code,
    required this.label,
    required this.fileName,
    required this.sizeMb,
    required this.installed,
  });

  final String code;
  final String label;
  final String fileName;
  final double sizeMb;
  final bool installed;

  factory AsrModelInfo.fromJson(Map<String, dynamic> json) {
    return AsrModelInfo(
      code: (json['code'] as String?) ?? '',
      label: (json['label'] as String?) ?? '',
      fileName: (json['fileName'] as String?) ?? '',
      sizeMb: (json['sizeMb'] as num?)?.toDouble() ?? 0.0,
      installed: json['installed'] == true,
    );
  }
}

/// Trạng thái hiện tại của TinyASR trên máy chủ.
class AsrStatus {
  const AsrStatus({
    required this.language,
    required this.languageLabel,
    required this.ready,
    required this.vadInstalled,
    required this.downloading,
    required this.downloadLanguage,
    required this.downloadStage,
    required this.downloadProgress,
    required this.downloadedBytes,
    required this.totalBytes,
    required this.error,
    required this.sampleRate,
    required this.models,
  });

  final String language;
  final String languageLabel;
  final bool ready;
  final bool vadInstalled;
  final bool downloading;
  final String downloadLanguage;
  final String downloadStage;
  final double downloadProgress;
  final int downloadedBytes;
  final int totalBytes;
  final String error;
  final int sampleRate;
  final List<AsrModelInfo> models;

  factory AsrStatus.fromJson(Map<String, dynamic> json) {
    final rawModels = json['models'];
    final models = <AsrModelInfo>[
      if (rawModels is List)
        for (final item in rawModels)
          if (item is Map)
            AsrModelInfo.fromJson(Map<String, dynamic>.from(item)),
    ];
    return AsrStatus(
      language: (json['language'] as String?) ?? 'vi',
      languageLabel: (json['languageLabel'] as String?) ?? 'Tiếng Việt',
      ready: json['ready'] == true,
      vadInstalled: json['vadInstalled'] == true,
      downloading: json['downloading'] == true,
      downloadLanguage: (json['downloadLanguage'] as String?) ?? '',
      downloadStage: (json['downloadStage'] as String?) ?? '',
      downloadProgress: ((json['downloadProgress'] as num?)?.toDouble() ?? 0.0)
          .clamp(0.0, 1.0),
      downloadedBytes: (json['downloadedBytes'] as num?)?.toInt() ?? 0,
      totalBytes: (json['totalBytes'] as num?)?.toInt() ?? 0,
      error: (json['error'] as String?) ?? '',
      sampleRate: (json['sampleRate'] as num?)?.toInt() ?? 16000,
      models: models,
    );
  }
}

/// Bản nháp nhận dạng theo thời gian thực khi người dùng đang nói.
class AsrPartialEvent {
  const AsrPartialEvent({
    required this.sessionId,
    required this.committed,
    required this.partial,
    required this.text,
  });

  final String sessionId;
  final String committed;
  final String partial;
  final String text;

  factory AsrPartialEvent.fromJson(Map<String, dynamic> json) {
    return AsrPartialEvent(
      sessionId: (json['sessionId'] as String?) ?? '',
      committed: (json['committed'] as String?) ?? '',
      partial: (json['partial'] as String?) ?? '',
      text: (json['text'] as String?) ?? '',
    );
  }
}

/// Kết quả cuối cùng sau lượt giải mã đầy đủ ngữ cảnh của TinyASR.
class AsrFinalEvent {
  const AsrFinalEvent({required this.sessionId, required this.text});

  final String sessionId;
  final String text;

  factory AsrFinalEvent.fromJson(Map<String, dynamic> json) {
    return AsrFinalEvent(
      sessionId: (json['sessionId'] as String?) ?? '',
      text: (json['text'] as String?) ?? '',
    );
  }
}

class AsrStartResult {
  const AsrStartResult({
    required this.ok,
    this.sessionId = '',
    this.language = 'vi',
    this.sampleRate = 16000,
    this.errorCode = '',
    this.error = '',
    this.status,
  });

  final bool ok;
  final String sessionId;
  final String language;
  final int sampleRate;
  final String errorCode;
  final String error;
  final AsrStatus? status;
}

class AsrStopResult {
  const AsrStopResult({
    required this.ok,
    this.sessionId = '',
    this.text = '',
    this.error = '',
  });

  final bool ok;
  final String sessionId;
  final String text;
  final String error;
}

enum VoiceInputPhase { idle, starting, recording, finalizing }
