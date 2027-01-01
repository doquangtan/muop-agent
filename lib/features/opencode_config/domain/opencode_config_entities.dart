/// Gói NPM mặc định cho provider tương thích OpenAI trong `opencode.json`.
const String kDefaultOpencodeNpm = '@ai-sdk/openai-compatible';

/// Kết quả có kiểu cho mọi thao tác REST với API `/api/opencode/*`.
/// Không ném ngoại lệ ra UI để giao diện luôn mở khóa được trạng thái bận.
class OpencodeResult<T> {
  const OpencodeResult._({required this.ok, this.data, this.error = ''});

  const OpencodeResult.success(T data)
    : this._(ok: true, data: data, error: '');

  const OpencodeResult.failure(String error)
    : this._(ok: false, data: null, error: error);

  final bool ok;
  final T? data;
  final String error;
}

/// Trạng thái cài đặt và chạy của `opencode` trên máy chủ (`GET /api/opencode/status`).
class OpencodeStatus {
  const OpencodeStatus({
    required this.installed,
    this.binaryPath = '',
    this.version = '',
    this.serverRunning = false,
    this.configPath = '',
    this.configExists = false,
  });

  final bool installed;
  final String binaryPath;
  final String version;
  final bool serverRunning;
  final String configPath;
  final bool configExists;

  factory OpencodeStatus.fromJson(Map<String, dynamic> json) => OpencodeStatus(
    installed: json['installed'] == true,
    binaryPath: _asString(json['binaryPath']),
    version: _asString(json['version']),
    serverRunning: json['serverRunning'] == true,
    configPath: _asString(json['configPath']),
    configExists: json['configExists'] == true,
  );
}

/// Một model khai báo trong provider của `opencode.json`.
class OpencodeProviderModel {
  const OpencodeProviderModel({
    required this.id,
    this.name = '',
    this.contextLimit,
    this.outputLimit,
  });

  final String id;
  final String name;
  final int? contextLimit;
  final int? outputLimit;

  OpencodeProviderModel copyWith({
    String? id,
    String? name,
    int? contextLimit,
    bool clearContextLimit = false,
    int? outputLimit,
    bool clearOutputLimit = false,
  }) => OpencodeProviderModel(
    id: id ?? this.id,
    name: name ?? this.name,
    contextLimit: clearContextLimit
        ? null
        : (contextLimit ?? this.contextLimit),
    outputLimit: clearOutputLimit ? null : (outputLimit ?? this.outputLimit),
  );

  factory OpencodeProviderModel.fromJson(Map<String, dynamic> json) =>
      OpencodeProviderModel(
        id: _asString(json['id']),
        name: _asString(json['name']),
        contextLimit: _asInt(json['contextLimit']),
        outputLimit: _asInt(json['outputLimit']),
      );
}

/// Một nhà cung cấp (provider) trong `opencode.json`.
/// API key từ máy chủ luôn ở dạng che ([apiKeyMasked]); không bao giờ lưu khóa gốc từ GET.
class OpencodeProviderConfig {
  const OpencodeProviderConfig({
    required this.id,
    this.name = '',
    this.npm = kDefaultOpencodeNpm,
    this.baseUrl = '',
    this.hasApiKey = false,
    this.apiKeyMasked = '',
    this.models = const [],
  });

  final String id;
  final String name;
  final String npm;
  final String baseUrl;
  final bool hasApiKey;
  final String apiKeyMasked;
  final List<OpencodeProviderModel> models;

  factory OpencodeProviderConfig.fromJson(Map<String, dynamic> json) {
    final rawModels = json['models'];
    final models = <OpencodeProviderModel>[];
    if (rawModels is List) {
      for (final item in rawModels) {
        if (item is Map) {
          models.add(
            OpencodeProviderModel.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    return OpencodeProviderConfig(
      id: _asString(json['id']),
      name: _asString(json['name']),
      npm: _asString(json['npm']).isNotEmpty
          ? _asString(json['npm'])
          : kDefaultOpencodeNpm,
      baseUrl: _asString(json['baseUrl']),
      hasApiKey: json['hasApiKey'] == true,
      apiKeyMasked: _asString(json['apiKeyMasked']),
      models: List.unmodifiable(models),
    );
  }
}

/// Dữ liệu cấu hình `opencode.json` từ máy chủ (`GET`/`PUT /api/opencode/config`).
class OpencodeConfigData {
  const OpencodeConfigData({
    this.path = '',
    this.exists = false,
    this.raw = '',
    this.config = const {},
    this.providers = const [],
    this.model = '',
    this.smallModel = '',
    this.warnings = const [],
  });

  static const OpencodeConfigData empty = OpencodeConfigData();

  final String path;
  final bool exists;
  final String raw;
  final Map<String, dynamic> config;
  final List<OpencodeProviderConfig> providers;
  final String model;
  final String smallModel;
  final List<String> warnings;

  factory OpencodeConfigData.fromJson(Map<String, dynamic> json) {
    final rawConfig = json['config'];
    final configMap = rawConfig is Map
        ? _deepCopyMap(Map<String, dynamic>.from(rawConfig))
        : const <String, dynamic>{};

    final rawProviders = json['providers'];
    final providers = <OpencodeProviderConfig>[];
    if (rawProviders is List) {
      for (final item in rawProviders) {
        if (item is Map) {
          providers.add(
            OpencodeProviderConfig.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }

    return OpencodeConfigData(
      path: _asString(json['path']),
      exists: json['exists'] == true,
      raw: _asString(json['raw']),
      config: configMap,
      providers: List.unmodifiable(providers),
      model: _asString(json['model']),
      smallModel: _asString(json['smallModel']),
      warnings: _asStringList(json['warnings']),
    );
  }
}

/// Kết quả kiểm tra hợp lệ từ `POST /api/opencode/config/validate`.
class OpencodeValidationResult {
  const OpencodeValidationResult({
    required this.ok,
    this.errors = const [],
    this.warnings = const [],
  });

  final bool ok;
  final List<String> errors;
  final List<String> warnings;

  factory OpencodeValidationResult.fromJson(Map<String, dynamic> json) =>
      OpencodeValidationResult(
        ok: json['ok'] == true,
        errors: _asStringList(json['errors']),
        warnings: _asStringList(json['warnings']),
      );
}

/// Một mục model trả về từ `GET /api/opencode/models`.
class OpencodeModelEntry {
  const OpencodeModelEntry({
    required this.id,
    this.providerId = '',
    this.modelId = '',
    this.name = '',
    this.provider = '',
  });

  final String id;
  final String providerId;
  final String modelId;
  final String name;
  final String provider;

  /// Nhãn thân thiện cho dropdown chọn model.
  String get displayLabel {
    final modelTitle = name.trim().isNotEmpty ? name.trim() : modelId.trim();
    final providerTitle = provider.trim().isNotEmpty
        ? provider.trim()
        : providerId.trim();
    if (modelTitle.isNotEmpty && providerTitle.isNotEmpty) {
      return '$providerTitle / $modelTitle ($id)';
    }
    if (modelTitle.isNotEmpty && modelTitle != id) {
      return '$modelTitle ($id)';
    }
    return id;
  }

  factory OpencodeModelEntry.fromJson(Map<String, dynamic> json) =>
      OpencodeModelEntry(
        id: _asString(json['id']),
        providerId: _asString(json['providerId']),
        modelId: _asString(json['modelId']),
        name: _asString(json['name']),
        provider: _asString(json['provider']),
      );
}

/// Bản nháp provider trên biểu mẫu UI.
/// Tách riêng [newApiKey] (chỉ có khi người dùng chủ động nhập khóa mới) với [apiKeyMasked]
/// để bảo đảm giá trị che từ server KHÔNG BAO GIỜ bị gửi lại làm khóa mới.
class OpencodeProviderDraft {
  const OpencodeProviderDraft({
    required this.id,
    this.originalId,
    this.name = '',
    this.npm = kDefaultOpencodeNpm,
    this.baseUrl = '',
    this.hasApiKey = false,
    this.apiKeyMasked = '',
    this.newApiKey = '',
    this.models = const [],
  });

  factory OpencodeProviderDraft.fromConfig(OpencodeProviderConfig cfg) =>
      OpencodeProviderDraft(
        id: cfg.id,
        originalId: cfg.id,
        name: cfg.name,
        npm: cfg.npm.isNotEmpty ? cfg.npm : kDefaultOpencodeNpm,
        baseUrl: cfg.baseUrl,
        hasApiKey: cfg.hasApiKey,
        apiKeyMasked: cfg.apiKeyMasked,
        newApiKey: '',
        models: List<OpencodeProviderModel>.of(cfg.models),
      );

  final String id;

  /// ID cũ trên server trước khi sửa (dùng giữ lại trường lạ của provider khi đổi tên ID).
  final String? originalId;
  final String name;
  final String npm;
  final String baseUrl;
  final bool hasApiKey;
  final String apiKeyMasked;

  /// Khóa API mới người dùng vừa nhập; rỗng nghĩa là giữ nguyên khóa đã lưu trên server.
  final String newApiKey;
  final List<OpencodeProviderModel> models;

  /// Có khóa mới hợp lệ cần gửi lên server hay không.
  /// Chặn cả trường hợp người dùng dán nhầm đúng chuỗi che [apiKeyMasked].
  bool get hasPendingNewApiKey {
    final trimmed = newApiKey.trim();
    if (trimmed.isEmpty) return false;
    if (apiKeyMasked.isNotEmpty && trimmed == apiKeyMasked.trim()) return false;
    return true;
  }

  OpencodeProviderDraft copyWith({
    String? id,
    String? originalId,
    String? name,
    String? npm,
    String? baseUrl,
    bool? hasApiKey,
    String? apiKeyMasked,
    String? newApiKey,
    List<OpencodeProviderModel>? models,
  }) => OpencodeProviderDraft(
    id: id ?? this.id,
    originalId: originalId ?? this.originalId,
    name: name ?? this.name,
    npm: npm ?? this.npm,
    baseUrl: baseUrl ?? this.baseUrl,
    hasApiKey: hasApiKey ?? this.hasApiKey,
    apiKeyMasked: apiKeyMasked ?? this.apiKeyMasked,
    newApiKey: newApiKey ?? this.newApiKey,
    models: models ?? this.models,
  );
}

/// Dựng đối tượng `config` gửi lên `PUT /api/opencode/config` từ biểu mẫu.
///
/// - Giữ nguyên các khóa cấp cao ngoài phạm vi biểu mẫu (ví dụ `$schema`, `mcp`, `agent`, ...).
/// - KHÔNG BAO GIỜ gửi [OpencodeProviderDraft.apiKeyMasked] làm `options.apiKey`:
///   nếu người dùng không nhập khóa mới, `apiKey` bị bỏ khỏi `options` để máy chủ giữ khóa cũ.
Map<String, dynamic> buildOpencodeConfigPayload({
  required Map<String, dynamic> baseConfig,
  required String model,
  required String smallModel,
  required List<OpencodeProviderDraft> providers,
}) {
  final out = _deepCopyMap(baseConfig);

  final trimmedModel = model.trim();
  if (trimmedModel.isNotEmpty) {
    out['model'] = trimmedModel;
  } else {
    out.remove('model');
  }

  final trimmedSmallModel = smallModel.trim();
  if (trimmedSmallModel.isNotEmpty) {
    out['small_model'] = trimmedSmallModel;
  } else {
    out.remove('small_model');
  }

  final baseProvidersRaw = baseConfig['provider'];
  final baseProviders = baseProvidersRaw is Map
      ? Map<String, dynamic>.from(baseProvidersRaw)
      : const <String, dynamic>{};

  final providersOut = <String, dynamic>{};
  for (final draft in providers) {
    final id = draft.id.trim();
    if (id.isEmpty) continue;

    final lookupKey = draft.originalId ?? id;
    final existingProviderRaw = baseProviders[lookupKey] ?? baseProviders[id];
    final providerMap = existingProviderRaw is Map
        ? _deepCopyMap(Map<String, dynamic>.from(existingProviderRaw))
        : <String, dynamic>{};

    final trimmedNpm = draft.npm.trim();
    providerMap['npm'] = trimmedNpm.isNotEmpty
        ? trimmedNpm
        : kDefaultOpencodeNpm;

    final trimmedName = draft.name.trim();
    if (trimmedName.isNotEmpty) {
      providerMap['name'] = trimmedName;
    } else {
      providerMap.remove('name');
    }

    final existingOptionsRaw = providerMap['options'];
    final optionsMap = existingOptionsRaw is Map
        ? _deepCopyMap(Map<String, dynamic>.from(existingOptionsRaw))
        : <String, dynamic>{};

    // Luôn xóa apiKey cũ (có thể là chuỗi đã che từ GET) trước khi quyết định có gửi khóa mới hay không.
    optionsMap.remove('apiKey');

    final trimmedBaseUrl = draft.baseUrl.trim();
    if (trimmedBaseUrl.isNotEmpty) {
      optionsMap['baseURL'] = trimmedBaseUrl;
    } else {
      optionsMap.remove('baseURL');
    }

    if (draft.hasPendingNewApiKey) {
      optionsMap['apiKey'] = draft.newApiKey.trim();
    }

    if (optionsMap.isNotEmpty) {
      providerMap['options'] = optionsMap;
    } else {
      providerMap.remove('options');
    }

    final existingModelsRaw = providerMap['models'];
    final existingModels = existingModelsRaw is Map
        ? Map<String, dynamic>.from(existingModelsRaw)
        : const <String, dynamic>{};

    final modelsOut = <String, dynamic>{};
    for (final m in draft.models) {
      final mId = m.id.trim();
      if (mId.isEmpty) continue;

      final existingModelRaw = existingModels[mId];
      final modelMap = existingModelRaw is Map
          ? _deepCopyMap(Map<String, dynamic>.from(existingModelRaw))
          : <String, dynamic>{};

      final mName = m.name.trim();
      if (mName.isNotEmpty) {
        modelMap['name'] = mName;
      } else {
        modelMap.remove('name');
      }

      final existingLimitRaw = modelMap['limit'];
      final limitMap = existingLimitRaw is Map
          ? _deepCopyMap(Map<String, dynamic>.from(existingLimitRaw))
          : <String, dynamic>{};

      if (m.contextLimit != null) {
        limitMap['context'] = m.contextLimit;
      } else {
        limitMap.remove('context');
      }

      if (m.outputLimit != null) {
        limitMap['output'] = m.outputLimit;
      } else {
        limitMap.remove('output');
      }

      if (limitMap.isNotEmpty) {
        modelMap['limit'] = limitMap;
      } else {
        modelMap.remove('limit');
      }

      modelsOut[mId] = modelMap;
    }

    if (modelsOut.isNotEmpty) {
      providerMap['models'] = modelsOut;
    } else {
      providerMap.remove('models');
    }

    providersOut[id] = providerMap;
  }

  if (providersOut.isNotEmpty) {
    out['provider'] = providersOut;
  } else {
    out.remove('provider');
  }

  return out;
}

/// Gom danh sách lựa chọn model cho dropdown từ danh sách server trả và model nháp trong biểu mẫu.
List<OpencodeModelEntry> mergeAvailableOpencodeModels({
  required List<OpencodeModelEntry> serverModels,
  required List<OpencodeProviderDraft> draftProviders,
}) {
  final seen = <String>{};
  final merged = <OpencodeModelEntry>[];

  for (final entry in serverModels) {
    if (entry.id.isEmpty || !seen.add(entry.id)) continue;
    merged.add(entry);
  }

  for (final provider in draftProviders) {
    final pid = provider.id.trim();
    if (pid.isEmpty) continue;
    final pLabel = provider.name.trim().isNotEmpty ? provider.name.trim() : pid;
    for (final model in provider.models) {
      final mid = model.id.trim();
      if (mid.isEmpty) continue;
      final fullId = '$pid/$mid';
      if (!seen.add(fullId)) continue;
      merged.add(
        OpencodeModelEntry(
          id: fullId,
          providerId: pid,
          modelId: mid,
          name: model.name.trim().isNotEmpty ? model.name.trim() : mid,
          provider: pLabel,
        ),
      );
    }
  }

  return merged;
}

String _asString(dynamic value) => value == null ? '' : '$value';

int? _asInt(dynamic value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim());
  return null;
}

List<String> _asStringList(dynamic value) {
  if (value is! List) return const [];
  return List.unmodifiable([
    for (final item in value)
      if (item != null && '$item'.trim().isNotEmpty) '$item'.trim(),
  ]);
}

Map<String, dynamic> _deepCopyMap(Map<String, dynamic> source) {
  final copy = <String, dynamic>{};
  source.forEach((key, value) {
    copy[key] = _deepCopyValue(value);
  });
  return copy;
}

dynamic _deepCopyValue(dynamic value) {
  if (value is Map) {
    return _deepCopyMap(Map<String, dynamic>.from(value));
  }
  if (value is List) {
    return [for (final item in value) _deepCopyValue(item)];
  }
  return value;
}
