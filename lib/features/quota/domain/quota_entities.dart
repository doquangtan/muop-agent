import 'package:muop_agent/features/bridge/domain/peer_models.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Provider có quota: khớp với `/api/quota/<provider>` của server
const String kQuotaProviderAgy = 'agy';
const String kQuotaProviderClaude = 'claude';
const String kQuotaProviderCodex = 'codex';

/// Tiền tố phạm vi quota của máy phụ (ví dụ `peer:agy`): quota lấy từ tài khoản máy phụ, không lẫn với máy chính
const String kPeerQuotaScopePrefix = 'peer:';

bool isPeerQuotaScope(String scope) => scope.startsWith(kPeerQuotaScopePrefix);

/// Provider gốc của phạm vi quota (`peer:claude` → `claude`)
String quotaProviderOf(String scope) =>
    isPeerQuotaScope(scope) ? scope.substring(kPeerQuotaScopePrefix.length) : scope;

/// Quy đổi id model (đang chọn ở chatbox) sang phạm vi quota.
/// Model máy phụ (`peer:...`) trả về `peer:agy`, `peer:claude` hoặc `peer:codex`.
String quotaScopeFromModel(String model) {
  final peer = isPeerModel(model);
  final raw = remoteModelId(model).trim();
  final base = raw.startsWith('codex:')
      ? kQuotaProviderCodex
      : providerOfModel(model) == 'claude-cli'
          ? kQuotaProviderClaude
          : kQuotaProviderAgy;
  return peer ? '$kPeerQuotaScopePrefix$base' : base;
}

/// Xác định phạm vi quota (`scope`) và model tương ứng (`model`, để chọn nhóm quota trong agy)
/// chỉ dựa theo model đang chọn ở chatbox, không phụ thuộc vào conversation hay lượt đang chạy.
/// Nếu chọn model trên máy bridge (`peer:...`), scope là `peer:agy`, `peer:claude` hoặc `peer:codex`.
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
  factory QuotaReport.missing(String provider, [String error = 'Chưa lấy được dữ liệu quota']) =>
      QuotaReport(provider: provider, groups: const [], error: error);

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
    final base = switch (quotaProviderOf(provider)) {
      kQuotaProviderClaude => 'Claude Code CLI',
      kQuotaProviderCodex => 'OpenAI Codex',
      _ => 'Antigravity (agy)',
    };
    return isPeerQuotaScope(provider) ? '$base (máy phụ)' : base;
  }
}

/// Quota của các provider: `GET /api/quota`
class QuotaSnapshot {
  const QuotaSnapshot({
    required this.agy,
    required this.claude,
    this.codex,
  });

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
