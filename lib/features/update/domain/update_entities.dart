/// Các thực thể (domain) cho tính năng cập nhật OTA của máy chủ và ứng dụng.
/// Tuân thủ hợp đồng JSON camelCase cho REST (`/api/update/*`) và Socket.IO (`update:status`).
library;

/// Trạng thái tiến trình cập nhật trên máy chủ.
/// Giá trị lạ hoặc thiếu luôn rơi về [UpdatePhase.idle] để giao diện an toàn.
enum UpdatePhase {
  idle('idle'),
  checking('checking'),
  available('available'),
  downloading('downloading'),
  ready('ready'),
  installing('installing'),
  restarting('restarting'),
  failed('failed');

  const UpdatePhase(this.apiValue);

  final String apiValue;

  static UpdatePhase fromApi(Object? raw) {
    final normalized = raw?.toString().trim().toLowerCase() ?? '';
    return switch (normalized) {
      'idle' => UpdatePhase.idle,
      'checking' => UpdatePhase.checking,
      'available' => UpdatePhase.available,
      'downloading' => UpdatePhase.downloading,
      'ready' => UpdatePhase.ready,
      'installing' => UpdatePhase.installing,
      'restarting' => UpdatePhase.restarting,
      'failed' => UpdatePhase.failed,
      _ => UpdatePhase.idle,
    };
  }
}

/// Nền tảng mà máy chủ đang chạy.
enum UpdatePlatform {
  linux('linux'),
  macos('macos'),
  other('other');

  const UpdatePlatform(this.apiValue);

  final String apiValue;

  static UpdatePlatform fromApi(Object? raw) {
    final normalized = raw?.toString().trim().toLowerCase() ?? '';
    return switch (normalized) {
      'linux' => UpdatePlatform.linux,
      'macos' => UpdatePlatform.macos,
      _ => UpdatePlatform.other,
    };
  }
}

/// Các thành phần được cập nhật cùng máy chủ (`components: {server, ui}`).
class UpdateComponents {
  const UpdateComponents({this.server = false, this.ui = false});

  final bool server;
  final bool ui;

  factory UpdateComponents.fromJson(Object? raw) {
    if (raw is! Map) return const UpdateComponents();
    return UpdateComponents(
      server: raw['server'] == true,
      ui: raw['ui'] == true,
    );
  }
}

/// Tiến độ tải gói cập nhật (`progress: {downloadedBytes, totalBytes}`).
class UpdateProgress {
  const UpdateProgress({this.downloadedBytes = 0, this.totalBytes = 0});

  final int downloadedBytes;
  final int totalBytes;

  /// Tỉ lệ hoàn thành trong [0, 1]; null khi chưa rõ tổng kích thước.
  double? get fraction {
    if (totalBytes <= 0) return null;
    return (downloadedBytes / totalBytes).clamp(0.0, 1.0);
  }

  /// Phần trăm hoàn thành (0..100); null khi chưa rõ tổng kích thước.
  int? get percent {
    final f = fraction;
    if (f == null) return null;
    return (f * 100).round().clamp(0, 100);
  }

  static UpdateProgress? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final downloaded = _parseNonNegInt(raw['downloadedBytes']);
    final total = _parseNonNegInt(raw['totalBytes']);
    return UpdateProgress(downloadedBytes: downloaded, totalBytes: total);
  }
}

/// Cấu hình kiểm tra cập nhật (`config: {url, autoCheck}`).
class UpdateConfig {
  const UpdateConfig({this.url = '', this.autoCheck = false});

  final String url;
  final bool autoCheck;

  factory UpdateConfig.fromJson(Object? raw) {
    if (raw is! Map) return const UpdateConfig();
    return UpdateConfig(
      url: _cleanString(raw['url']),
      autoCheck: raw['autoCheck'] == true,
    );
  }

  Map<String, dynamic> toJson() => {'url': url, 'autoCheck': autoCheck};

  UpdateConfig copyWith({String? url, bool? autoCheck}) => UpdateConfig(
    url: url ?? this.url,
    autoCheck: autoCheck ?? this.autoCheck,
  );
}

/// Kết quả đọc/lưu cấu hình (`GET/POST /api/update/config`).
class UpdateConfigResult {
  const UpdateConfigResult({
    required this.ok,
    this.config = const UpdateConfig(),
    this.error,
  });

  final bool ok;
  final UpdateConfig config;
  final String? error;

  factory UpdateConfigResult.fromJson(Map<String, dynamic> json) {
    final nested = json['config'];
    final cfg = nested is Map
        ? UpdateConfig.fromJson(nested)
        : UpdateConfig.fromJson(json);
    final ok = json.containsKey('ok') ? json['ok'] == true : true;
    return UpdateConfigResult(
      ok: ok,
      config: cfg,
      error: _nullableString(json['error']),
    );
  }

  factory UpdateConfigResult.failure(String error) =>
      UpdateConfigResult(ok: false, error: error);
}

/// Bản phát hành mới nhất cho ứng dụng trên THIẾT BỊ ĐANG KẾT NỐI (`client` trong `UpdateStatus`).
/// Độc lập với pha cập nhật của máy chủ + giao diện của máy đang kết nối: lấy từ manifest, không phụ thuộc
/// phiên bản máy chủ. Máy chỉ cài client dùng các đường tải này để tự cập nhật.
class ClientRelease {
  const ClientRelease({
    this.latestVersion,
    this.publishedAt,
    this.notes = '',
    this.apkUrl,
    this.linuxUiUrl,
    this.macosPkgUrl,
  });

  final String? latestVersion;
  final String? publishedAt;
  final String notes;
  final String? apkUrl;
  final String? linuxUiUrl;
  final String? macosPkgUrl;

  /// Server đã kiểm tra manifest và có số phiên bản để so sánh.
  bool get hasVersion => latestVersion != null && latestVersion!.isNotEmpty;

  /// Đọc khối `client`; máy chủ cũ chỉ có khối `mobile` (không có URL gói desktop) vẫn dùng được.
  factory ClientRelease.fromJson(Object? raw) {
    if (raw is! Map) return const ClientRelease();
    return ClientRelease(
      latestVersion: _nullableString(raw['latestVersion']),
      publishedAt: _nullableString(raw['publishedAt']),
      notes: _cleanString(raw['notes']),
      apkUrl: _nullableString(raw['apkUrl']),
      linuxUiUrl: _nullableString(raw['linuxUiUrl']),
      macosPkgUrl: _nullableString(raw['macosPkgUrl']),
    );
  }
}

/// Trạng thái tổng thể của tính năng cập nhật (`GET /api/update/status` và socket `update:status`).
class UpdateStatus {
  const UpdateStatus({
    this.ok = false,
    this.currentVersion = '',
    this.platform = UpdatePlatform.other,
    this.components = const UpdateComponents(),
    this.state = UpdatePhase.idle,
    this.latestVersion,
    this.notes = '',
    this.publishedAt,
    this.mandatory = false,
    this.checkedAt,
    this.progress,
    this.error,
    this.blockedReason,
    this.apkUrl,
    this.installCommand,
    this.client = const ClientRelease(),
    this.config = const UpdateConfig(),
  });

  final bool ok;
  final String currentVersion;
  final UpdatePlatform platform;
  final UpdateComponents components;
  final UpdatePhase state;
  final String? latestVersion;
  final String notes;
  final String? publishedAt;
  final bool mandatory;
  final String? checkedAt;
  final UpdateProgress? progress;
  final String? error;
  final String? blockedReason;
  final String? apkUrl;
  final String? installCommand;

  /// Bản phát hành cho ứng dụng trên thiết bị đang kết nối, tách khỏi `state`/`latestVersion` của máy chủ.
  final ClientRelease client;
  final UpdateConfig config;

  /// `state == idle` và `latestVersion == currentVersion` (hoặc không mới hơn) nghĩa là đã mới nhất.
  bool get isUpToDate {
    if (state != UpdatePhase.idle) return false;
    final latest = latestVersion;
    if (latest == null || latest.isEmpty) return true;
    if (currentVersion.isEmpty) return false;
    if (latest == currentVersion) return true;
    return compareVersions(latest, currentVersion) <= 0;
  }

  /// Máy chủ đang cài đặt hoặc khởi động lại để hoàn tất cập nhật.
  bool get isUpdating =>
      state == UpdatePhase.installing || state == UpdatePhase.restarting;

  /// Có tiến trình nền đang diễn ra (không nên bấm kiểm tra lại).
  bool get isBusyPhase =>
      state == UpdatePhase.checking ||
      state == UpdatePhase.downloading ||
      state == UpdatePhase.installing ||
      state == UpdatePhase.restarting;

  /// Nên hiện dải thông báo nhỏ trên sidebar dashboard.
  bool get shouldShowBanner => switch (state) {
    UpdatePhase.available ||
    UpdatePhase.downloading ||
    UpdatePhase.ready ||
    UpdatePhase.installing ||
    UpdatePhase.restarting => true,
    UpdatePhase.idle || UpdatePhase.checking || UpdatePhase.failed => false,
  };

  factory UpdateStatus.fromJson(Map<String, dynamic> json) {
    final ok = json.containsKey('ok') ? json['ok'] == true : true;
    return UpdateStatus(
      ok: ok,
      currentVersion: _cleanString(json['currentVersion']),
      platform: UpdatePlatform.fromApi(json['platform']),
      components: UpdateComponents.fromJson(json['components']),
      state: UpdatePhase.fromApi(json['state']),
      latestVersion: _nullableString(json['latestVersion']),
      notes: _cleanString(json['notes']),
      publishedAt: _nullableString(json['publishedAt']),
      mandatory: json['mandatory'] == true,
      checkedAt: _nullableString(json['checkedAt']),
      progress: UpdateProgress.tryFromJson(json['progress']),
      error: _nullableString(json['error']),
      blockedReason: _nullableString(json['blockedReason']),
      apkUrl: _nullableString(json['apkUrl']),
      installCommand: _nullableString(json['installCommand']),
      client: ClientRelease.fromJson(json['client'] ?? json['mobile']),
      config: UpdateConfig.fromJson(json['config']),
    );
  }

  factory UpdateStatus.failure(String error) =>
      UpdateStatus(ok: false, state: UpdatePhase.idle, error: error);

  UpdateStatus copyWith({
    bool? ok,
    String? currentVersion,
    UpdatePlatform? platform,
    UpdateComponents? components,
    UpdatePhase? state,
    Object? latestVersion = _sentinel,
    String? notes,
    Object? publishedAt = _sentinel,
    bool? mandatory,
    Object? checkedAt = _sentinel,
    Object? progress = _sentinel,
    Object? error = _sentinel,
    Object? blockedReason = _sentinel,
    Object? apkUrl = _sentinel,
    Object? installCommand = _sentinel,
    ClientRelease? client,
    UpdateConfig? config,
  }) {
    return UpdateStatus(
      ok: ok ?? this.ok,
      currentVersion: currentVersion ?? this.currentVersion,
      platform: platform ?? this.platform,
      components: components ?? this.components,
      state: state ?? this.state,
      latestVersion: identical(latestVersion, _sentinel)
          ? this.latestVersion
          : latestVersion as String?,
      notes: notes ?? this.notes,
      publishedAt: identical(publishedAt, _sentinel)
          ? this.publishedAt
          : publishedAt as String?,
      mandatory: mandatory ?? this.mandatory,
      checkedAt: identical(checkedAt, _sentinel)
          ? this.checkedAt
          : checkedAt as String?,
      progress: identical(progress, _sentinel)
          ? this.progress
          : progress as UpdateProgress?,
      error: identical(error, _sentinel) ? this.error : error as String?,
      blockedReason: identical(blockedReason, _sentinel)
          ? this.blockedReason
          : blockedReason as String?,
      apkUrl: identical(apkUrl, _sentinel) ? this.apkUrl : apkUrl as String?,
      installCommand: identical(installCommand, _sentinel)
          ? this.installCommand
          : installCommand as String?,
      client: client ?? this.client,
      config: config ?? this.config,
    );
  }
}

/// Kết quả gọi `POST /api/update/apply`.
class UpdateApplyResult {
  const UpdateApplyResult({
    required this.ok,
    this.needsPassword = false,
    this.passwordKind,
    this.error,
    this.blockedReason,
    this.httpStatus = 200,
    this.status,
  });

  final bool ok;
  final bool needsPassword;
  final String? passwordKind;
  final String? error;
  final String? blockedReason;
  final int httpStatus;
  final UpdateStatus? status;

  /// Bị chặn cài (HTTP 409 hoặc server trả `blockedReason`).
  bool get isBlocked =>
      httpStatus == 409 || (blockedReason != null && blockedReason!.isNotEmpty);

  factory UpdateApplyResult.fromJson(
    Map<String, dynamic> json, {
    int httpStatus = 200,
  }) {
    final statusRaw = json['status'];
    final parsedStatus = statusRaw is Map
        ? UpdateStatus.fromJson(Map<String, dynamic>.from(statusRaw))
        : null;
    final topBlocked = _nullableString(json['blockedReason']);
    final resolvedBlocked =
        topBlocked ??
        parsedStatus?.blockedReason ??
        (httpStatus == 409 ? _nullableString(json['error']) : null);
    return UpdateApplyResult(
      ok: json['ok'] == true && httpStatus < 400,
      needsPassword: json['needsPassword'] == true,
      passwordKind: _nullableString(json['passwordKind']),
      error: _nullableString(json['error']),
      blockedReason: resolvedBlocked,
      httpStatus: httpStatus,
      status: parsedStatus,
    );
  }

  factory UpdateApplyResult.failure(String error, {int httpStatus = 0}) =>
      UpdateApplyResult(ok: false, error: error, httpStatus: httpStatus);
}

const _sentinel = Object();

String _cleanString(Object? raw) {
  if (raw == null) return '';
  if (raw is String) return raw.trim();
  if (raw is num || raw is bool) return '$raw';
  return '';
}

String? _nullableString(Object? raw) {
  final value = _cleanString(raw);
  return value.isEmpty ? null : value;
}

int _parseNonNegInt(Object? raw) {
  if (raw is int) return raw < 0 ? 0 : raw;
  if (raw is num) {
    final v = raw.toInt();
    return v < 0 ? 0 : v;
  }
  if (raw is String) {
    final v = int.tryParse(raw.trim()) ?? 0;
    return v < 0 ? 0 : v;
  }
  return 0;
}

({List<int> core, int? build})? _parseVersionParts(String raw) {
  var text = raw.trim();
  if (text.isEmpty) return null;
  if (text.startsWith('v') || text.startsWith('V')) {
    text = text.substring(1).trim();
  }
  if (text.isEmpty) return null;

  String corePart = text;
  int? build;
  final sepIdx = text.indexOf(RegExp(r'[-+]'));
  if (sepIdx >= 0) {
    corePart = text.substring(0, sepIdx);
    final suffix = text.substring(sepIdx + 1).trim();
    build = int.tryParse(suffix);
  }

  final rawSegments = corePart.split('.');
  final core = <int>[];
  for (final seg in rawSegments) {
    final parsed = int.tryParse(seg.trim());
    if (parsed == null) return null;
    core.add(parsed);
  }
  if (core.isEmpty) return null;
  return (core: core, build: build);
}

/// So sánh hai chuỗi phiên bản theo SemVer (`< 0` nếu [a] cũ hơn [b], `0` nếu bằng, `> 0` nếu mới hơn).
/// Hỗ trợ tiền tố `v` và hậu tố build số (`1.1.22+22` / `1.1.22-22`).
/// Nếu phần `major.minor.patch` bằng nhau và chỉ một bên có số build (vd `1.1.22` vs `1.1.22-22`), coi là bằng nhau.
int compareVersions(String a, String b) {
  final pa = _parseVersionParts(a);
  final pb = _parseVersionParts(b);
  if (pa == null && pb == null) return a.trim().compareTo(b.trim());
  if (pa == null) return -1;
  if (pb == null) return 1;

  final maxLen = pa.core.length > pb.core.length
      ? pa.core.length
      : pb.core.length;
  for (var i = 0; i < maxLen; i++) {
    final va = i < pa.core.length ? pa.core[i] : 0;
    final vb = i < pb.core.length ? pb.core[i] : 0;
    if (va != vb) return va.compareTo(vb);
  }
  if (pa.build != null && pb.build != null) {
    return pa.build!.compareTo(pb.build!);
  }
  return 0;
}

/// `true` khi bản phát hành mới hơn app đang chạy ([appVersion] nên có dạng `1.1.26-26`).
bool isClientUpdateAvailable(String? appVersion, ClientRelease release) {
  final app = appVersion?.trim() ?? '';
  final latest = release.latestVersion?.trim() ?? '';
  if (app.isEmpty || latest.isEmpty) return false;
  if (_parseVersionParts(app) == null || _parseVersionParts(latest) == null) {
    return false;
  }
  return compareVersions(latest, app) > 0;
}

/// Trả về `true` nếu phiên bản app trên máy khách cũ hơn phiên bản `currentVersion` của máy chủ.
bool isAppOlderThanServer(String? appVersion, String? serverVersion) {
  final app = appVersion?.trim() ?? '';
  final server = serverVersion?.trim() ?? '';
  if (app.isEmpty || server.isEmpty) return false;
  if (_parseVersionParts(app) == null || _parseVersionParts(server) == null) {
    return false;
  }
  return compareVersions(app, server) < 0;
}
