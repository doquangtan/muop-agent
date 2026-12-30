/// Một mục cài đặt hệ thống trên máy chủ (Chia sẻ màn hình, uinput, Wake-on-LAN...)
/// theo `GET /api/server/system-toggles`.
class SystemToggleItem {
  const SystemToggleItem({
    required this.id,
    required this.label,
    required this.description,
    required this.enabled,
    required this.supported,
    required this.requiresSudo,
    required this.state,
    required this.detail,
  });

  final String id;
  final String label;
  final String description;
  final bool enabled;
  final bool supported;
  final bool requiresSudo;
  final String state;
  final String detail;

  factory SystemToggleItem.fromJson(Map<String, dynamic> json) {
    return SystemToggleItem(
      id: '${json['id'] ?? ''}',
      label: '${json['label'] ?? ''}',
      description: '${json['description'] ?? ''}',
      enabled: json['enabled'] == true,
      supported: json['supported'] == true,
      requiresSudo: json['requiresSudo'] == true,
      state: '${json['state'] ?? ''}',
      detail: '${json['detail'] ?? ''}',
    );
  }
}

/// Trạng thái tổng thể của các công tắc cài đặt hệ thống máy chủ.
class SystemTogglesStatus {
  const SystemTogglesStatus({
    required this.ok,
    required this.platform,
    required this.hasSavedSudoPassword,
    required this.needsSudoPassword,
    required this.items,
  });

  final bool ok;
  final String platform;
  final bool hasSavedSudoPassword;
  final bool needsSudoPassword;
  final List<SystemToggleItem> items;

  factory SystemTogglesStatus.fromJson(Map<String, dynamic> json) {
    final raw = json['items'];
    final items = raw is List
        ? raw
              .whereType<Map>()
              .map(
                (e) => SystemToggleItem.fromJson(Map<String, dynamic>.from(e)),
              )
              .toList()
        : <SystemToggleItem>[];
    return SystemTogglesStatus(
      ok: json['ok'] == true,
      platform: '${json['platform'] ?? ''}',
      hasSavedSudoPassword: json['hasSavedSudoPassword'] == true,
      needsSudoPassword: json['needsSudoPassword'] == true,
      items: items,
    );
  }
}

/// Kết quả gọi `POST /api/server/system-toggles`.
class SystemToggleActionResult {
  const SystemToggleActionResult({
    required this.ok,
    required this.needsPassword,
    this.passwordKind,
    this.error,
    this.status,
  });

  final bool ok;
  final bool needsPassword;
  final String? passwordKind;
  final String? error;
  final SystemTogglesStatus? status;

  factory SystemToggleActionResult.fromJson(Map<String, dynamic> json) {
    final rawKind = json['passwordKind'];
    final kindText = rawKind is String ? rawKind.trim() : '';
    final rawError = json['error'];
    final errorText = rawError != null ? '$rawError'.trim() : '';
    final rawStatus = json['status'];
    return SystemToggleActionResult(
      ok: json['ok'] == true,
      needsPassword: json['needsPassword'] == true,
      passwordKind: kindText.isNotEmpty ? kindText : null,
      error: errorText.isNotEmpty ? errorText : null,
      status: rawStatus is Map
          ? SystemTogglesStatus.fromJson(Map<String, dynamic>.from(rawStatus))
          : null,
    );
  }
}

/// Lỗi từ máy chủ khi đọc hoặc cập nhật cài đặt hệ thống (thông báo tiếng Việt).
class SystemTogglesException implements Exception {
  const SystemTogglesException(this.message);

  final String message;

  @override
  String toString() => message;
}
