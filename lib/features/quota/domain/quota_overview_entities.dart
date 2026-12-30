import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Một tài khoản/môi trường CLI trong `GET /api/quota/overview`.
class CliQuotaOverviewItem {
  const CliQuotaOverviewItem({
    required this.id,
    required this.provider,
    this.cliName = '',
    this.environment = 'Main',
    this.accountId = '',
    this.accountLabel = '',
    this.account = '',
    this.plan = '',
    this.loggedIn = false,
    this.enabled = true,
    this.groups = const [],
    this.error = '',
    this.verificationUrl = '',
  });

  factory CliQuotaOverviewItem.fromJson(Map<String, dynamic> json) {
    final parsedGroups = <ModelQuotaGroup>[];
    final rawGroups = json['groups'];
    if (rawGroups is List) {
      for (final item in rawGroups) {
        if (item is Map) {
          parsedGroups.add(
            ModelQuotaGroup.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    final rawEnv = '${json['environment'] ?? ''}'.trim();
    return CliQuotaOverviewItem(
      id: '${json['id'] ?? ''}',
      provider: '${json['provider'] ?? ''}',
      cliName: '${json['cliName'] ?? ''}',
      environment: rawEnv.isNotEmpty ? rawEnv : 'Main',
      accountId: '${json['accountId'] ?? ''}',
      accountLabel: '${json['accountLabel'] ?? ''}',
      account: '${json['account'] ?? ''}',
      plan: '${json['plan'] ?? ''}',
      loggedIn: json['loggedIn'] == true,
      enabled: json['enabled'] != false,
      groups: parsedGroups,
      error: '${json['error'] ?? ''}',
      verificationUrl: '${json['verificationUrl'] ?? ''}',
    );
  }

  final String id;
  final String provider;
  final String cliName;
  final String environment;
  final String accountId;
  final String accountLabel;
  final String account;
  final String plan;
  final bool loggedIn;
  final bool enabled;
  final List<ModelQuotaGroup> groups;
  final String error;
  final String verificationUrl;

  static String _defaultCliName(String provider) => switch (provider) {
    'claude' => 'Claude',
    'codex' => 'Codex',
    'agy' => 'Antigravity',
    _ => provider.trim().isNotEmpty ? provider.trim() : 'CLI',
  };

  /// Tiêu đề chuẩn: `Tên CLI · Môi trường · Tài khoản`.
  String get headerLine {
    final cliDisplay = cliName.trim().isNotEmpty
        ? cliName.trim()
        : _defaultCliName(provider);
    final label = accountLabel.trim();
    final envTrim = environment.trim();
    final envPart = (envTrim == 'Sandbox' && label.isNotEmpty)
        ? 'Sandbox ($label)'
        : (envTrim.isNotEmpty ? envTrim : 'Main');
    final acctTrim = account.trim();
    final accountPart = acctTrim.isNotEmpty
        ? acctTrim
        : (label.isNotEmpty ? label : 'Mặc định');
    return '$cliDisplay · $envPart · $accountPart';
  }

  bool get hasData => groups.any((g) => g.buckets.isNotEmpty);

  bool get needsVerification {
    final lower = error.toLowerCase();
    return verificationUrl.isNotEmpty ||
        lower.contains('verification required') ||
        lower.contains('validation_required');
  }

  /// Tìm bucket 5 giờ trong một nhóm quota.
  static ModelQuotaBucket? findFiveHourBucket(ModelQuotaGroup g) {
    for (final b in g.buckets) {
      if (b.window == '5h' ||
          b.bucketId == 'five_hour' ||
          b.bucketId.endsWith('-5h')) {
        return b;
      }
    }
    return null;
  }

  /// Tìm bucket tuần trong một nhóm quota.
  static ModelQuotaBucket? findWeeklyBucket(ModelQuotaGroup g) {
    for (final b in g.buckets) {
      if (b.window == 'weekly' ||
          b.bucketId == 'seven_day' ||
          b.bucketId.endsWith('-weekly')) {
        return b;
      }
    }
    return null;
  }

  /// Các bucket không khớp 5h/tuần (giữ nguyên thứ tự để không bỏ sót dữ liệu).
  static List<ModelQuotaBucket> otherBuckets(ModelQuotaGroup g) {
    final fiveHour = findFiveHourBucket(g);
    final weekly = findWeeklyBucket(g);
    return [
      for (final b in g.buckets)
        if (!identical(b, fiveHour) && !identical(b, weekly)) b,
    ];
  }
}

/// Phản hồi tổng hợp `GET /api/quota/overview`.
class CliQuotaOverview {
  const CliQuotaOverview({
    required this.ok,
    required this.items,
    this.error = '',
  });

  factory CliQuotaOverview.error(String message) =>
      CliQuotaOverview(ok: false, items: const [], error: message);

  factory CliQuotaOverview.fromJson(Map<String, dynamic> json) {
    final parsedItems = <CliQuotaOverviewItem>[];
    final rawItems = json['items'];
    if (rawItems is List) {
      for (final item in rawItems) {
        if (item is Map) {
          parsedItems.add(
            CliQuotaOverviewItem.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    final ok = json.containsKey('ok')
        ? json['ok'] == true
        : rawItems is List;
    return CliQuotaOverview(
      ok: ok,
      items: parsedItems,
      error: '${json['error'] ?? ''}',
    );
  }

  final bool ok;
  final List<CliQuotaOverviewItem> items;
  final String error;
}
