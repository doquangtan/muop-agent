import 'package:muop_agent/features/bridge/domain/peer_models.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Provider có quota: khớp với `/api/quota/<provider>` của server
const String kQuotaProviderAgy = 'agy';
const String kQuotaProviderClaude = 'claude';

/// Tiền tố phạm vi quota của máy phụ (ví dụ `peer:agy`): quota lấy từ tài khoản máy phụ, không lẫn với máy chính
const String kPeerQuotaScopePrefix = 'peer:';

bool isPeerQuotaScope(String scope) => scope.startsWith(kPeerQuotaScopePrefix);

/// Provider gốc của phạm vi quota (`peer:claude` → `claude`)
String quotaProviderOf(String scope) =>
    isPeerQuotaScope(scope) ? scope.substring(kPeerQuotaScopePrefix.length) : scope;

/// Quy đổi provider (`claude-cli`, `agy`, `peer:claude-cli`, `peer:agy`) sang phạm vi quota.
String quotaScopeFromProvider(String provider) {
  final trimmed = provider.trim();
  final peer = isPeerModel(trimmed);
  final raw = remoteModelId(trimmed);
  final base = (raw == 'claude-cli' || raw == kQuotaProviderClaude)
      ? kQuotaProviderClaude
      : kQuotaProviderAgy;
  return peer ? '$kPeerQuotaScopePrefix$base' : base;
}

/// Quy đổi id model (đang chọn ở chatbox) sang phạm vi quota.
String quotaScopeFromModel(String model) {
  final peer = isPeerModel(model);
  final base = providerOfModel(model) == 'claude-cli'
      ? kQuotaProviderClaude
      : kQuotaProviderAgy;
  return peer ? '$kPeerQuotaScopePrefix$base' : base;
}

String _quotaScopeFromStepModel(
  String rawModel, {
  required String fallbackSource,
}) {
  final trimmed = rawModel.trim();
  final peer = isPeerModel(trimmed);
  final bare = remoteModelId(trimmed).trim();
  final lower = bare.toLowerCase();
  final String base;
  if (lower.startsWith('claude-cli:')) {
    base = kQuotaProviderClaude;
  } else if (lower.startsWith('agy:') ||
      lower == 'agy' ||
      lower.contains('gemini')) {
    base = kQuotaProviderAgy;
  } else if (lower.startsWith('claude') ||
      lower == 'sonnet' ||
      lower == 'opus' ||
      lower == 'haiku') {
    base = kQuotaProviderClaude;
  } else {
    base = fallbackSource == 'claude-cli'
        ? kQuotaProviderClaude
        : kQuotaProviderAgy;
  }
  return peer ? '$kPeerQuotaScopePrefix$base' : base;
}

/// Xác định phạm vi quota (`scope`) và model tương ứng (`model`, để chọn nhóm quota trong agy)
/// cho màn chat đang mở:
/// - Nếu có lượt đang phản hồi (`activeStream.isRunning`) hoặc có lượt phản hồi cuối cùng
///   (`PLANNER_RESPONSE` gần nhất trong `session.steps`), hiển thị quota của đúng agent đó.
/// - Nếu chưa có lượt nào (cuộc chat mới hoặc chưa có phản hồi), hiển thị quota theo model đang chọn ở chatbox.
/// - Ở màn chung (không chọn conversation và không ở chế độ tạo mới), trả `scope: ''`.
({String scope, String model}) resolveQuotaTarget({
  required ConversationSession? session,
  required ChatTurnStreamState? activeStream,
  required bool isNewConversationMode,
  required String selectedModel,
}) {
  if (!isNewConversationMode && session == null) {
    return (scope: '', model: selectedModel);
  }
  if (isNewConversationMode || session == null) {
    return (scope: quotaScopeFromModel(selectedModel), model: selectedModel);
  }
  if (activeStream != null && activeStream.isRunning) {
    if (activeStream.provider.isNotEmpty) {
      return (
        scope: quotaScopeFromProvider(activeStream.provider),
        model: activeStream.model.isNotEmpty ? activeStream.model : selectedModel,
      );
    }
    if (activeStream.model.isNotEmpty) {
      return (
        scope: quotaScopeFromModel(activeStream.model),
        model: activeStream.model,
      );
    }
  }
  for (var i = session.steps.length - 1; i >= 0; i--) {
    final step = session.steps[i];
    if (step.type != 'PLANNER_RESPONSE') continue;
    final scope = step.provider.isNotEmpty
        ? quotaScopeFromProvider(step.provider)
        : (step.model.isNotEmpty
              ? _quotaScopeFromStepModel(
                  step.model,
                  fallbackSource: session.source,
                )
              : quotaScopeFromProvider(session.source));
    return (
      scope: scope,
      model: step.model.isNotEmpty ? step.model : selectedModel,
    );
  }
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

  String get providerLabel => provider == kQuotaProviderClaude
      ? 'Claude Code CLI'
      : 'Antigravity (agy)';
}

/// Quota của cả hai provider: `GET /api/quota`
class QuotaSnapshot {
  const QuotaSnapshot({required this.agy, required this.claude});

  factory QuotaSnapshot.fromJson(Map<String, dynamic> json) => QuotaSnapshot(
        agy: _reportOf(json, kQuotaProviderAgy),
        claude: _reportOf(json, kQuotaProviderClaude),
      );

  final QuotaReport agy;
  final QuotaReport claude;

  static QuotaReport _reportOf(Map<String, dynamic> json, String provider) {
    final value = json[provider];
    if (value is Map) {
      return QuotaReport.fromJson(provider, Map<String, dynamic>.from(value));
    }
    return QuotaReport.missing(provider, 'Không đọc được dữ liệu quota');
  }
}
