import 'package:muop_agent/features/chat/domain/handoff_model.dart';
import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Provider có quota: khớp với `/api/quota/<provider>` của server
const String kQuotaProviderAgy = 'agy';
const String kQuotaProviderClaude = 'claude';
const String kQuotaProviderCodex = 'codex';

/// Quy đổi id model (đang chọn ở chatbox) sang phạm vi quota (`claude`, `codex`, `opencode` hoặc `agy`).
/// `opencode` không có dữ liệu quota ở server, không rơi về `agy`.
String quotaScopeFromModel(String model) {
  final raw = model.trim();
  if (raw.startsWith('codex:')) return kQuotaProviderCodex;
  if (isOpencodeModelId(raw)) return kOpencodeProvider;
  return providerOfModel(raw) == 'claude-cli'
      ? kQuotaProviderClaude
      : kQuotaProviderAgy;
}

/// Xác định phạm vi quota (`scope`) và model tương ứng (`model`, để chọn nhóm quota trong agy)
/// chỉ dựa theo model đang chọn ở chatbox, không phụ thuộc vào conversation hay lượt đang chạy.
({String scope, String model}) resolveQuotaTarget({
  required String selectedModel,
}) {
  return (scope: quotaScopeFromModel(selectedModel), model: selectedModel);
}

/// Quota của một provider. Khi không lấy được dữ liệu thì `groups` rỗng và `error` ghi lý do.
class QuotaReport {
  const QuotaReport({
    required this.provider,
    required this.groups,
    this.error = '',
    this.loading = false,
    this.verificationUrl = '',
  });

  /// Báo cáo khi chưa có dữ liệu (chưa tải, không kết nối được server...)
  factory QuotaReport.missing(
    String provider, [
    String error = 'Chưa lấy được dữ liệu quota',
  ]) => QuotaReport(provider: provider, groups: const [], error: error);

  /// Đang chờ server đọc quota (chưa có dữ liệu cũ để hiển thị)
  factory QuotaReport.loading(String provider) =>
      QuotaReport(provider: provider, groups: const [], loading: true);

  factory QuotaReport.fromJson(String provider, Map<String, dynamic> json) {
    final groups = <ModelQuotaGroup>[];
    if (json['groups'] is List) {
      for (final item in json['groups'] as List) {
        if (item is Map) {
          groups.add(ModelQuotaGroup.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return QuotaReport(
      provider: '${json['provider'] ?? provider}',
      groups: groups,
      error: '${json['error'] ?? ''}',
      verificationUrl: '${json['verificationUrl'] ?? ''}',
    );
  }

  final String provider;
  final List<ModelQuotaGroup> groups;
  final String error;
  final bool loading;

  /// URL xác minh tài khoản Google khi agy báo `VALIDATION_REQUIRED` (Verification Required)
  final String verificationUrl;

  /// Tài khoản agy đang cần xác minh trên trình duyệt
  bool get needsVerification =>
      verificationUrl.isNotEmpty ||
      error.toLowerCase().contains('verification required') ||
      error.toLowerCase().contains('validation_required');

  /// Có ít nhất một cửa sổ quota để hiển thị
  bool get hasData => groups.any((g) => g.buckets.isNotEmpty);

  String get providerLabel {
    return switch (provider) {
      kQuotaProviderClaude => 'Claude Code CLI',
      kQuotaProviderCodex => 'OpenAI Codex',
      kOpencodeProvider => 'opencode',
      _ => 'Antigravity (agy)',
    };
  }
}

/// Quota của các provider: `GET /api/quota`
class QuotaSnapshot {
  const QuotaSnapshot({required this.agy, required this.claude, this.codex});

  factory QuotaSnapshot.fromJson(Map<String, dynamic> json) => QuotaSnapshot(
    agy: _reportOf(json, kQuotaProviderAgy),
    claude: _reportOf(json, kQuotaProviderClaude),
    codex: json['codex'] is Map
        ? QuotaReport.fromJson(
            kQuotaProviderCodex,
            Map<String, dynamic>.from(json['codex'] as Map),
          )
        : QuotaReport.missing(
            kQuotaProviderCodex,
            'Không đọc được dữ liệu quota',
          ),
  );

  final QuotaReport agy;
  final QuotaReport claude;
  final QuotaReport? codex;

  static QuotaReport _reportOf(Map<String, dynamic> json, String provider) {
    final value = json[provider];
    if (value is Map) {
      return QuotaReport.fromJson(provider, Map<String, dynamic>.from(value));
    }
    return QuotaReport.missing(provider, 'Không đọc được dữ liệu quota');
  }
}

/// Đường dẫn REST quota của một provider; có `accountId` thì thêm `?accountId=` (tài khoản sandbox),
/// rỗng hoặc `main` là tài khoản chính Main (không query, như cũ).
String quotaProviderPath(String provider, {String accountId = ''}) {
  final id = accountId.trim();
  if (id.isEmpty || id.toLowerCase() == 'main') {
    return '/api/quota/$provider';
  }
  return '/api/quota/$provider?accountId=${Uri.encodeQueryComponent(id)}';
}

/// Cập nhật quota của một tài khoản sandbox (socket `quotas:update` có `accountId` và `provider`).
class QuotaAccountUpdate {
  const QuotaAccountUpdate({
    required this.accountId,
    required this.provider,
    required this.report,
  });

  final String accountId;
  final String provider;
  final QuotaReport report;

  /// Bóc payload `quotas:update`. Trả `null` nếu là bản chụp của tài khoản chính Main
  /// (không có `accountId`) hoặc payload thiếu `provider`/báo cáo.
  static QuotaAccountUpdate? tryFromJson(Map<String, dynamic> json) {
    final accountId = '${json['accountId'] ?? ''}'.trim();
    if (accountId.isEmpty || accountId.toLowerCase() == 'main') return null;
    final provider = '${json['provider'] ?? ''}'.trim();
    if (provider.isEmpty) return null;
    final raw = json[provider];
    if (raw is! Map) return null;
    return QuotaAccountUpdate(
      accountId: accountId,
      provider: provider,
      report: QuotaReport.fromJson(provider, Map<String, dynamic>.from(raw)),
    );
  }
}
