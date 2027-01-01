/// Mô hình dữ liệu điều phối đa model (PM Mode & Delegation).
library;

import 'dart:convert';

import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/delegation/domain/account_model.dart';

/// Tên model dễ đọc kèm mức suy luận, ví dụ `claude-cli:claude-haiku-5-5-high` → `Claude Haiku 5.5 (High)`,
/// `agy:gemini-4-neon-high` → `Gemini 4 Neon (High)`. Bỏ tiền tố provider và hậu tố tài khoản sandbox.
/// [labels] (nhãn do máy chủ công bố theo id) được ưu tiên khi có.
String shortPmModelName(
  String model, {
  Map<String, String> labels = const {},
  List<String> effortLevels = kFallbackEffortLevels,
}) {
  final trimmed = splitSandboxModel(model).base;
  if (trimmed.isEmpty) return '';
  final display = formatModelDisplay(
    trimmed,
    labels: labels,
    effortLevels: effortLevels,
  );
  return display.isEmpty ? trimmed : display;
}

/// Nhãn provider hiển thị theo tiền tố model.
String pmProviderLabel(String model) {
  final trimmed = model.trim();
  if (trimmed.startsWith('claude-cli:')) return 'Claude';
  if (trimmed.startsWith('codex:')) return 'Codex';
  if (isOpencodeModelId(trimmed)) return 'opencode';
  return 'agy';
}

/// Nhãn tiếng Việt cho loại lỗi sub-agent (`failureKind`).
String pmFailureKindLabel(String failureKind) => switch (failureKind) {
  'rate_limit' => 'hết quota',
  'fallback_exhausted' => 'hết model dự phòng',
  'cli_error' => 'lỗi CLI',
  'worker_blocked' => 'worker bị chặn',
  'quota_ceiling' => 'Quota CLI điều phối dưới mức tối thiểu',
  'test_failed' => 'Tester phát hiện lỗi',
  'interrupted' => 'gián đoạn',
  '' => 'không rõ nguyên nhân',
  _ => failureKind,
};

/// Nhãn tiếng Việt cho kết luận đóng kế hoạch (`verdict`).
String pmVerdictLabel(String verdict) => switch (verdict) {
  'pass' => 'Đạt',
  'unresolved' => 'Chưa giải quyết',
  'rejected' => 'Đã từ chối',
  'cancelled' => 'Đã hủy',
  '' => 'không rõ',
  _ => verdict,
};

/// Nhãn tiếng Việt cho trạng thái task trong kế hoạch PM.
String pmTaskStatusLabel(String status, {String? planStatus}) =>
    switch (status) {
      'planned' when planStatus == 'pending_approval' => 'Chờ duyệt',
      'planned' => 'Chờ chạy',
      'queued' => 'Đang xếp hàng',
      'running' => 'Đang chạy',
      'completed' => 'Hoàn tất',
      'failed' => 'Thất bại',
      'blocked' => 'Bị chặn',
      'superseded' => 'Đã thay thế',
      'skipped' => 'Đã bỏ qua',
      'cancelled' => 'Đã hủy',
      'interrupted' => 'Gián đoạn',
      _ => status,
    };

/// Nhãn tiếng Việt ngắn cho loại sự kiện PM (`kind`).
String pmEventKindLabel(String kind) => switch (kind) {
  'plan_approved' => 'Đã duyệt kế hoạch',
  'plan_rejected' => 'Đã từ chối kế hoạch',
  'task_started' => 'Task bắt đầu',
  'task_completed' => 'Task hoàn tất',
  'task_failed' => 'Task lỗi',
  'task_blocked' => 'Task bị chặn',
  'task_fallback' => 'Chuyển model dự phòng',
  'task_cancelled' => 'Task đã hủy',
  'task_superseded' => 'Task đã thay thế',
  'task_skipped' => 'Task đã bỏ qua',
  'decision_required' => 'Đang chờ model chính quyết định',
  'verify_requested' => 'Đang kiểm chứng',
  'plan_closed' => 'Đã đóng kế hoạch',
  'coordinator_changed' => 'Đổi điều phối viên',
  'plan_revision_requested' => 'Đã yêu cầu sửa kế hoạch',
  'plan_revised' => 'Đã sửa kế hoạch',
  'health_check' => 'Kiểm tra sức khỏe task',
  '' => 'Sự kiện PM',
  _ => 'Sự kiện PM ($kind)',
};

List<String> _stringListOf(Object? raw) {
  if (raw is! List) return const <String>[];
  return [for (final item in raw) '$item'];
}

List<String> _strictStringListOf(Object? raw) {
  if (raw is! List) return const <String>[];
  return [
    for (final item in raw)
      if (item is String && item.trim().isNotEmpty) item.trim(),
  ];
}

Map<String, dynamic> _mapOf(Object? raw) {
  if (raw is Map<String, dynamic>) return raw;
  if (raw is Map) return Map<String, dynamic>.from(raw);
  return const <String, dynamic>{};
}

String _strOf(Object? raw) => raw == null ? '' : '$raw';

int _intOf(Object? raw, {int fallback = 0}) {
  if (raw is num) return raw.toInt();
  if (raw is String) return int.tryParse(raw.trim()) ?? fallback;
  return fallback;
}

class DelegationModelRule {
  const DelegationModelRule({
    required this.model,
    this.enabled = true,
    this.roleHint = '',
    this.maxConcurrent = 2,
    this.skipWhenQuotaBelowPct,
    this.complexities = const [],
  });

  final String model;
  final bool enabled;
  final String roleHint;
  final int maxConcurrent;
  final int? skipWhenQuotaBelowPct;

  /// Các độ khó wave mà model này được ưu tiên đảm nhận (`'small'`, `'medium'`, `'large'`).
  /// Rỗng = áp dụng cho mọi độ khó / fallback theo thứ tự Priority.
  final List<String> complexities;

  String get providerLabel => pmProviderLabel(model);

  String get shortName => shortPmModelName(model);

  DelegationModelRule copyWith({
    String? model,
    bool? enabled,
    String? roleHint,
    int? maxConcurrent,
    int? skipWhenQuotaBelowPct,
    List<String>? complexities,
    bool clearQuota = false,
  }) => DelegationModelRule(
    model: model ?? this.model,
    enabled: enabled ?? this.enabled,
    roleHint: roleHint ?? this.roleHint,
    maxConcurrent: maxConcurrent ?? this.maxConcurrent,
    skipWhenQuotaBelowPct: clearQuota
        ? null
        : (skipWhenQuotaBelowPct ?? this.skipWhenQuotaBelowPct),
    complexities: complexities ?? this.complexities,
  );

  Map<String, dynamic> toJson() => {
    'model': model,
    'enabled': enabled,
    'roleHint': roleHint,
    'maxConcurrent': maxConcurrent,
    'skipWhenQuotaBelowPct': skipWhenQuotaBelowPct,
    'complexities': complexities,
  };

  factory DelegationModelRule.fromJson(Map<String, dynamic> json) {
    final rawComplexities = json['complexities'];
    final complexities = <String>[];
    if (rawComplexities is List) {
      for (final item in rawComplexities) {
        final s = '$item'.trim().toLowerCase();
        if ((s == 'small' || s == 'medium' || s == 'large') &&
            !complexities.contains(s)) {
          complexities.add(s);
        }
      }
    }
    return DelegationModelRule(
      model: _strOf(json['model']),
      enabled: json['enabled'] != false,
      roleHint: _strOf(json['roleHint']),
      maxConcurrent: _intOf(json['maxConcurrent'], fallback: 2),
      skipWhenQuotaBelowPct: (json['skipWhenQuotaBelowPct'] as num?)?.toInt(),
      complexities: complexities,
    );
  }
}

class DelegationSettings {
  const DelegationSettings({
    this.enabled = true,
    this.models = const [],
    this.maxDepth = 1,
    this.maxSubagents = 6,
    this.maxConcurrentTotal = 2,
    this.autoFallbackOnError = true,
    this.autoApprovePlan = false,
    this.defaultTimeoutSecs = 600,
    this.maxTaskRetries = 2,
    this.decisionTimeoutMins = 15,
    this.maxVerifyRounds = 3,
    this.coordinatorQuotaCeilingPct = 0,
    this.complexityModels = const {},
  });

  final bool enabled;
  final List<DelegationModelRule> models;
  final int maxDepth;
  final int maxSubagents;
  final int maxConcurrentTotal;
  final bool autoFallbackOnError;
  final bool autoApprovePlan;
  final int defaultTimeoutSecs;
  final int maxTaskRetries;
  final int decisionTimeoutMins;
  final int maxVerifyRounds;

  /// Mức quota 5 giờ CÒN LẠI tối thiểu (0..100, 0 = tắt). Khi quota 5h còn lại
  /// của CLI cùng loại với điều phối viên thấp hơn mức này thì không giao việc
  /// cho model cùng CLI đó.
  final int coordinatorQuotaCeilingPct;

  /// Ưu tiên model theo độ khó của task/wave (`'small'` | `'medium'` | `'large'` → model ID).
  final Map<String, String> complexityModels;

  DelegationSettings copyWith({
    bool? enabled,
    List<DelegationModelRule>? models,
    int? maxDepth,
    int? maxSubagents,
    int? maxConcurrentTotal,
    bool? autoFallbackOnError,
    bool? autoApprovePlan,
    int? defaultTimeoutSecs,
    int? maxTaskRetries,
    int? decisionTimeoutMins,
    int? maxVerifyRounds,
    int? coordinatorQuotaCeilingPct,
    Map<String, String>? complexityModels,
  }) => DelegationSettings(
    enabled: enabled ?? this.enabled,
    models: models ?? this.models,
    maxDepth: maxDepth ?? this.maxDepth,
    maxSubagents: maxSubagents ?? this.maxSubagents,
    maxConcurrentTotal: maxConcurrentTotal ?? this.maxConcurrentTotal,
    autoFallbackOnError: autoFallbackOnError ?? this.autoFallbackOnError,
    autoApprovePlan: autoApprovePlan ?? this.autoApprovePlan,
    defaultTimeoutSecs: defaultTimeoutSecs ?? this.defaultTimeoutSecs,
    maxTaskRetries: maxTaskRetries ?? this.maxTaskRetries,
    decisionTimeoutMins: decisionTimeoutMins ?? this.decisionTimeoutMins,
    maxVerifyRounds: maxVerifyRounds ?? this.maxVerifyRounds,
    coordinatorQuotaCeilingPct:
        coordinatorQuotaCeilingPct ?? this.coordinatorQuotaCeilingPct,
    complexityModels: complexityModels ?? this.complexityModels,
  );

  Map<String, dynamic> toJson() => {
    'enabled': enabled,
    'models': models.map((m) => m.toJson()).toList(),
    'maxDepth': maxDepth,
    'maxSubagents': maxSubagents,
    'maxConcurrentTotal': maxConcurrentTotal,
    'autoFallbackOnError': autoFallbackOnError,
    'autoApprovePlan': autoApprovePlan,
    'defaultTimeoutSecs': defaultTimeoutSecs,
    'maxTaskRetries': maxTaskRetries,
    'decisionTimeoutMins': decisionTimeoutMins,
    'maxVerifyRounds': maxVerifyRounds,
    'coordinatorQuotaCeilingPct': coordinatorQuotaCeilingPct,
    'complexityModels': complexityModels,
  };

  factory DelegationSettings.fromJson(Map<String, dynamic> json) {
    final raw = json['models'];
    final list = <DelegationModelRule>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          list.add(
            DelegationModelRule.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    final complexityModels = <String, String>{};
    final rawComplexity = json['complexityModels'];
    if (rawComplexity is Map) {
      rawComplexity.forEach((k, v) {
        final key = '$k'.trim().toLowerCase();
        final val = '$v'.trim();
        if ((key == 'small' || key == 'medium' || key == 'large') &&
            val.isNotEmpty) {
          complexityModels[key] = val;
        }
      });
    }
    return DelegationSettings(
      enabled: json['enabled'] != false,
      models: list,
      maxDepth: _intOf(json['maxDepth'], fallback: 1),
      maxSubagents: _intOf(json['maxSubagents'], fallback: 6),
      maxConcurrentTotal: _intOf(json['maxConcurrentTotal'], fallback: 2),
      autoFallbackOnError: json['autoFallbackOnError'] != false,
      autoApprovePlan: json['autoApprovePlan'] == true,
      defaultTimeoutSecs: _intOf(json['defaultTimeoutSecs'], fallback: 600),
      maxTaskRetries: _intOf(json['maxTaskRetries'], fallback: 2).clamp(0, 10),
      decisionTimeoutMins: _intOf(
        json['decisionTimeoutMins'],
        fallback: 15,
      ).clamp(1, 240),
      maxVerifyRounds: _intOf(
        json['maxVerifyRounds'],
        fallback: 3,
      ).clamp(1, 10),
      coordinatorQuotaCeilingPct: _intOf(
        json['coordinatorQuotaCeilingPct'],
        fallback: 0,
      ).clamp(0, 100),
      complexityModels: complexityModels,
    );
  }
}

/// Phần đầu thông báo lỗi khi kế hoạch PM khóa khung chat (khớp `server/src/delegation/lock.rs`).
const String kPmLockErrorPrefix = 'Kế hoạch PM đang chạy';

/// `true` nếu thông báo lỗi là do khóa PM.
bool isPmLockError(String error) =>
    error.trimLeft().startsWith(kPmLockErrorPrefix);

/// Trạng thái khóa nút PM, model và mức suy nghĩ của chuỗi hội thoại.
class PmModeLock {
  const PmModeLock({
    required this.planId,
    required this.status,
    required this.total,
    required this.completed,
    required this.running,
  });

  final String planId;
  final String status;
  final int total;
  final int completed;
  final int running;

  factory PmModeLock.fromJson(Map<String, dynamic> json) => PmModeLock(
    planId: _strOf(json['planId']),
    status: _strOf(json['status']),
    total: _intOf(json['total']),
    completed: _intOf(json['completed']),
    running: _intOf(json['running']),
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PmModeLock &&
          planId == other.planId &&
          status == other.status &&
          total == other.total &&
          completed == other.completed &&
          running == other.running;

  @override
  int get hashCode => Object.hash(planId, status, total, completed, running);
}

class PmModeStatus {
  const PmModeStatus({
    required this.conversationId,
    required this.rootConversationId,
    required this.enabled,
    required this.featureEnabled,
    required this.configuredModelCount,
    required this.depth,
    required this.maxDepth,
    required this.usedSubagents,
    required this.maxSubagents,
    required this.remainingSubagents,
    required this.runningSubagents,
    required this.maxConcurrentTotal,
    this.lock,
  });

  final String conversationId;
  final String rootConversationId;
  final bool enabled;
  final bool featureEnabled;
  final int configuredModelCount;
  final int depth;
  final int maxDepth;
  final int usedSubagents;
  final int maxSubagents;
  final int remainingSubagents;
  final int runningSubagents;
  final int maxConcurrentTotal;
  final PmModeLock? lock;

  factory PmModeStatus.fromJson(Map<String, dynamic> json) => PmModeStatus(
    conversationId: _strOf(json['conversationId']),
    rootConversationId: _strOf(json['rootConversationId']),
    enabled: json['enabled'] == true,
    featureEnabled: json['featureEnabled'] != false,
    configuredModelCount: _intOf(json['configuredModelCount']),
    depth: _intOf(json['depth']),
    maxDepth: _intOf(json['maxDepth'], fallback: 1),
    usedSubagents: _intOf(json['usedSubagents']),
    maxSubagents: _intOf(json['maxSubagents'], fallback: 6),
    remainingSubagents: _intOf(json['remainingSubagents'], fallback: 6),
    runningSubagents: _intOf(json['runningSubagents']),
    maxConcurrentTotal: _intOf(json['maxConcurrentTotal'], fallback: 2),
    lock: json['lock'] is Map
        ? PmModeLock.fromJson(Map<String, dynamic>.from(json['lock'] as Map))
        : null,
  );
}

/// Một task con trong bản phân rã công việc của PM Mode.
class PmPlanTask {
  const PmPlanTask({
    required this.id,
    required this.title,
    required this.role,
    required this.prompt,
    required this.status,
    this.preferredRoleHint = '',
    this.requestedModel = '',
    this.assignedModel = '',
    this.priorityRank,
    this.wave = 0,
    this.scopeFiles = const [],
    this.dependsOn = const [],
    this.acceptanceCriteria = const [],
    this.estimatedComplexity = 'medium',
    this.taskId = '',
    this.childConversationId = '',
    this.summary = '',
    this.error = '',
    this.fallbackAttempts = 0,
    this.retriesUsed = 0,
    this.filesModified = const [],
    this.userNote = '',
    this.noteStatus = '',
    this.coordinatorReply = '',
  });

  final String id;
  final String title;
  final String role;
  final String preferredRoleHint;
  final String requestedModel;
  final String assignedModel;
  final int? priorityRank;
  final int wave;
  final List<String> scopeFiles;
  final List<String> dependsOn;
  final String prompt;
  final List<String> acceptanceCriteria;
  final String estimatedComplexity;
  final String status;
  final String taskId;
  final String childConversationId;
  final String summary;
  final String error;
  final int fallbackAttempts;
  final int retriesUsed;
  final List<String> filesModified;

  /// Ghi chú của người dùng cho bước này khi kế hoạch đang chờ duyệt (rỗng = không có).
  final String userNote;

  /// `''` (không có ghi chú) | `open` (chờ điều phối viên xử lý) | `addressed` (đã trả lời/sửa).
  final String noteStatus;

  /// Phản hồi của điều phối viên cho ghi chú.
  final String coordinatorReply;

  /// Ghi chú đang chờ điều phối viên xử lý (khớp điều kiện `revision_event` phía server).
  bool get hasOpenNote => noteStatus == 'open' && userNote.isNotEmpty;

  String get providerLabel => pmProviderLabel(assignedModel);

  String get shortModelName {
    final short = shortPmModelName(assignedModel);
    return short.isEmpty ? 'auto' : short;
  }

  String get statusLabel => pmTaskStatusLabel(status);

  String get complexityLabel => switch (estimatedComplexity) {
    'small' => 'Nhỏ',
    'large' => 'Lớn',
    _ => 'Vừa',
  };

  factory PmPlanTask.fromJson(Map<String, dynamic> json) => PmPlanTask(
    id: _strOf(json['id']),
    title: _strOf(json['title']),
    role: json['role'] == null ? 'worker' : _strOf(json['role']),
    preferredRoleHint: _strOf(json['preferredRoleHint']),
    requestedModel: _strOf(json['requestedModel']),
    assignedModel: _strOf(json['assignedModel']),
    priorityRank: (json['priorityRank'] as num?)?.toInt(),
    wave: _intOf(json['wave']),
    scopeFiles: _stringListOf(json['scopeFiles']),
    dependsOn: _stringListOf(json['dependsOn']),
    prompt: _strOf(json['prompt']),
    acceptanceCriteria: _stringListOf(json['acceptanceCriteria']),
    estimatedComplexity: json['estimatedComplexity'] == null
        ? 'medium'
        : _strOf(json['estimatedComplexity']),
    status: json['status'] == null ? 'planned' : _strOf(json['status']),
    taskId: _strOf(json['taskId']),
    childConversationId: _strOf(json['childConversationId']),
    summary: _strOf(json['summary']),
    error: _strOf(json['error']),
    fallbackAttempts: _intOf(json['fallbackAttempts']),
    retriesUsed: _intOf(json['retriesUsed']),
    filesModified: _stringListOf(json['filesModified']),
    userNote: _strOf(json['userNote']),
    noteStatus: _strOf(json['noteStatus']),
    coordinatorReply: _strOf(json['coordinatorReply']),
  );
}

/// Kế hoạch phân rã công việc chuẩn từ PM Mode.
class PmPlan {
  const PmPlan({
    required this.planId,
    required this.rootConversationId,
    required this.parentConversationId,
    required this.projectPath,
    required this.goal,
    required this.status,
    required this.tasks,
    this.assumptions = const [],
    this.verificationSteps = const [],
    this.autoApproved = false,
    this.rejectReason = '',
    this.verifyRound = 0,
    this.revision = 0,
    this.revisionRequested = false,
    this.createdAt = '',
    this.updatedAt = '',
  });

  final String planId;
  final String rootConversationId;
  final String parentConversationId;
  final String projectPath;
  final String goal;
  final List<String> assumptions;
  final List<String> verificationSteps;
  final String status;
  final bool autoApproved;
  final String rejectReason;
  final int verifyRound;

  /// Số lần kế hoạch đã được điều phối viên sửa khi chờ duyệt.
  final int revision;

  /// Người dùng đã yêu cầu điều phối viên sửa và chưa có bản sửa mới.
  final bool revisionRequested;
  final List<PmPlanTask> tasks;
  final String createdAt;
  final String updatedAt;

  /// Các bước đang có ghi chú chờ điều phối viên xử lý, theo thứ tự trong kế hoạch.
  List<PmPlanTask> get openNotes =>
      tasks.where((t) => t.hasOpenNote).toList(growable: false);

  bool get isPendingApproval => status == 'pending_approval';
  bool get isExecuting => status == 'executing' || status == 'approved';
  bool get isVerifying => status == 'verifying';
  bool get isNeedsFix => status == 'needs_fix';
  bool get isUnresolved => status == 'unresolved';
  bool get isActive =>
      isPendingApproval || isExecuting || isVerifying || isNeedsFix;

  /// Kế hoạch đang khóa nút PM, model và mức suy nghĩ (khớp `server/src/delegation/lock.rs`).
  bool get isChatLocking =>
      status == 'approved' ||
      status == 'executing' ||
      status == 'verifying' ||
      status == 'needs_fix';

  /// Tổng task tính tiến độ khóa (không tính task đã bị thay thế).
  int get lockTotalCount => tasks.where((t) => t.status != 'superseded').length;

  /// Số task đã hoàn thành/bỏ qua khi tính tiến độ khóa.
  int get lockCompletedCount => tasks
      .where((t) => t.status == 'completed' || t.status == 'skipped')
      .length;

  int get completedCount => tasks.where((t) => t.status == 'completed').length;
  int get runningCount => tasks.where((t) => t.status == 'running').length;
  int get failedCount => tasks.where((t) => t.status == 'failed').length;
  int get blockedCount => tasks.where((t) => t.status == 'blocked').length;
  int get skippedCount => tasks.where((t) => t.status == 'skipped').length;
  int get supersededCount =>
      tasks.where((t) => t.status == 'superseded').length;

  String get statusLabel => switch (status) {
    'pending_approval' => 'Chờ duyệt',
    'approved' => 'Đã duyệt',
    'executing' =>
      runningCount > 0
          ? 'Hoàn thành $completedCount/${tasks.length} · Đang thực thi $runningCount'
          : 'Hoàn thành $completedCount/${tasks.length}',
    'verifying' =>
      verifyRound > 0
          ? 'Đang kiểm chứng (vòng $verifyRound)'
          : 'Đang kiểm chứng',
    'needs_fix' => 'Cần sửa',
    'unresolved' => 'Chưa giải quyết',
    'completed' => 'Hoàn tất $completedCount/${tasks.length}',
    'failed' => 'Có lỗi ($failedCount/${tasks.length})',
    'rejected' => 'Đã từ chối',
    'cancelled' => 'Đã hủy',
    _ => status,
  };

  factory PmPlan.fromJson(Map<String, dynamic> json) {
    final rawTasks = json['tasks'];
    final tasks = <PmPlanTask>[];
    if (rawTasks is List) {
      for (final item in rawTasks) {
        if (item is Map) {
          tasks.add(PmPlanTask.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return PmPlan(
      planId: _strOf(json['planId']),
      rootConversationId: _strOf(json['rootConversationId']),
      parentConversationId: _strOf(json['parentConversationId']),
      projectPath: _strOf(json['projectPath']),
      goal: _strOf(json['goal']),
      assumptions: _stringListOf(json['assumptions']),
      verificationSteps: _stringListOf(json['verificationSteps']),
      status: json['status'] == null
          ? 'pending_approval'
          : _strOf(json['status']),
      autoApproved: json['autoApproved'] == true,
      rejectReason: _strOf(json['rejectReason']),
      verifyRound: _intOf(json['verifyRound']),
      revision: _intOf(json['revision']),
      revisionRequested: json['revisionRequested'] == true,
      tasks: tasks,
      createdAt: _strOf(json['createdAt']),
      updatedAt: _strOf(json['updatedAt']),
    );
  }
}

/// Tiến trình đang chạy của một task PM (`delegation:stream`): đuôi văn bản live của lượt con.
/// Lượt con không hiện trong sidebar nên tiến trình chỉ xuất hiện trên màn sơ đồ PM.
class PmChildStream {
  const PmChildStream({
    required this.taskId,
    required this.rootConversationId,
    required this.streamingText,
    required this.isRunning,
    this.conversationId = '',
    this.thinkingText = '',
    this.thinkingTokens = 0,
    this.activeStepType = '',
    this.error = '',
    this.model = '',
  });

  final String taskId;
  final String rootConversationId;
  final String conversationId;
  final String streamingText;
  final String thinkingText;
  final int thinkingTokens;
  final bool isRunning;
  final String activeStepType;
  final String error;
  final String model;

  /// Trả null khi thiếu `taskId` (không gắn được vào task nào)
  static PmChildStream? fromJson(Map<String, dynamic> json) {
    final taskId = _strOf(json['taskId']);
    if (taskId.isEmpty) return null;
    return PmChildStream(
      taskId: taskId,
      rootConversationId: _strOf(json['rootConversationId']),
      conversationId: _strOf(json['conversationId']),
      streamingText: _strOf(json['streamingText']),
      thinkingText: _strOf(json['thinkingText']),
      thinkingTokens: _intOf(json['thinkingTokens']),
      isRunning: json['isRunning'] == true,
      activeStepType: _strOf(json['activeStepType']),
      error: _strOf(json['error']),
      model: _strOf(json['model']),
    );
  }
}

/// Báo cáo cấu trúc do sub-agent trả về (`task_completed.report`).
class PmEventTaskReport {
  const PmEventTaskReport({
    this.status = '',
    this.summary = '',
    this.filesChanged = const [],
    this.checks = const [],
    this.issues = const [],
  });

  final String status;
  final String summary;
  final List<String> filesChanged;
  final List<String> checks;
  final List<String> issues;

  factory PmEventTaskReport.fromJson(Map<String, dynamic> json) =>
      PmEventTaskReport(
        status: _strOf(json['status']),
        summary: _strOf(json['summary']),
        filesChanged: _stringListOf(json['filesChanged']),
        checks: _stringListOf(json['checks']),
        issues: _stringListOf(json['issues']),
      );
}

/// Kết quả dở dang khi task lỗi (`task_failed.partial`).
class PmEventPartialResult {
  const PmEventPartialResult({
    this.summary = '',
    this.filesModified = const [],
  });

  final String summary;
  final List<String> filesModified;

  bool get isEmpty => summary.trim().isEmpty && filesModified.isEmpty;

  factory PmEventPartialResult.fromJson(Map<String, dynamic> json) =>
      PmEventPartialResult(
        summary: _strOf(json['summary']),
        filesModified: _stringListOf(json['filesModified']),
      );
}

/// Payload của sự kiện `task_completed`.
class PmEventTaskCompletedPayload {
  const PmEventTaskCompletedPayload({
    this.planTaskId = '',
    this.title = '',
    this.model = '',
    this.summary = '',
    this.filesModified = const [],
    this.durationSecs = 0,
    this.reportParsed = false,
    this.report,
  });

  final String planTaskId;
  final String title;
  final String model;
  final String summary;
  final List<String> filesModified;
  final int durationSecs;
  final bool reportParsed;
  final PmEventTaskReport? report;

  factory PmEventTaskCompletedPayload.fromJson(Map<String, dynamic> json) {
    final rawReport = json['report'];
    return PmEventTaskCompletedPayload(
      planTaskId: _strOf(json['planTaskId']),
      title: _strOf(json['title']),
      model: _strOf(json['model']),
      summary: _strOf(json['summary']),
      filesModified: _stringListOf(json['filesModified']),
      durationSecs: _intOf(json['durationSecs']),
      reportParsed: json['reportParsed'] == true,
      report: rawReport is Map
          ? PmEventTaskReport.fromJson(Map<String, dynamic>.from(rawReport))
          : null,
    );
  }
}

/// Payload của sự kiện `task_failed`.
class PmEventTaskFailedPayload {
  const PmEventTaskFailedPayload({
    this.planTaskId = '',
    this.title = '',
    this.model = '',
    this.failureKind = '',
    this.error = '',
    this.fallbackHistory = const [],
    this.partial,
    this.retriesUsed = 0,
    this.maxTaskRetries = 0,
    this.options = const [],
    this.suggestedModels = const [],
    this.quotaHint = '',
    this.recommendations = const [],
    this.fixHint = '',
  });

  final String planTaskId;
  final String title;
  final String model;
  final String failureKind;
  final String error;
  final List<String> fallbackHistory;
  final PmEventPartialResult? partial;
  final int retriesUsed;
  final int maxTaskRetries;
  final List<String> options;
  final List<String> suggestedModels;

  /// Gợi ý tiếng Việt của server khi lỗi liên quan quota (rỗng nếu không có).
  final String quotaHint;

  /// Danh sách khuyến nghị sửa lỗi do worker tester trả về (rỗng nếu không có).
  final List<String> recommendations;

  /// Gợi ý hướng xử lý ngắn do server gắn cho lỗi kiểm thử (rỗng nếu không có).
  final String fixHint;

  factory PmEventTaskFailedPayload.fromJson(Map<String, dynamic> json) {
    final rawPartial = json['partial'];
    return PmEventTaskFailedPayload(
      planTaskId: _strOf(json['planTaskId']),
      title: _strOf(json['title']),
      model: _strOf(json['model']),
      failureKind: _strOf(json['failureKind']),
      error: _strOf(json['error']),
      fallbackHistory: _stringListOf(json['fallbackHistory']),
      partial: rawPartial is Map
          ? PmEventPartialResult.fromJson(Map<String, dynamic>.from(rawPartial))
          : null,
      retriesUsed: _intOf(json['retriesUsed']),
      maxTaskRetries: _intOf(json['maxTaskRetries']),
      options: _stringListOf(json['options']),
      suggestedModels: _stringListOf(json['suggestedModels']),
      quotaHint: _strOf(json['quotaHint']).trim(),
      recommendations: _strictStringListOf(json['recommendations']),
      fixHint: json['fixHint'] is String
          ? (json['fixHint'] as String).trim()
          : '',
    );
  }
}

/// Một task đang chờ model chính quyết định (`decision_required.pending[]`).
class PmEventPendingDecision {
  const PmEventPendingDecision({
    this.planTaskId = '',
    this.taskId = '',
    this.failureKind = '',
    this.error = '',
  });

  final String planTaskId;
  final String taskId;
  final String failureKind;
  final String error;

  factory PmEventPendingDecision.fromJson(Map<String, dynamic> json) =>
      PmEventPendingDecision(
        planTaskId: _strOf(json['planTaskId']),
        taskId: _strOf(json['taskId']),
        failureKind: _strOf(json['failureKind']),
        error: _strOf(json['error']),
      );
}

/// Payload của sự kiện `decision_required`.
class PmEventDecisionRequiredPayload {
  const PmEventDecisionRequiredPayload({
    this.pending = const [],
    this.deadlineAt = '',
  });

  final List<PmEventPendingDecision> pending;
  final String deadlineAt;

  DateTime? get deadlineTime =>
      deadlineAt.trim().isEmpty ? null : DateTime.tryParse(deadlineAt.trim());

  factory PmEventDecisionRequiredPayload.fromJson(Map<String, dynamic> json) {
    final rawPending = json['pending'];
    final pending = <PmEventPendingDecision>[];
    if (rawPending is List) {
      for (final item in rawPending) {
        if (item is Map) {
          pending.add(
            PmEventPendingDecision.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    return PmEventDecisionRequiredPayload(
      pending: pending,
      deadlineAt: _strOf(json['deadlineAt']),
    );
  }
}

/// `verify_requested.tasks` là mảng object `{planTaskId,title,status,...}` (chuỗi thô vẫn được nhận).
List<String> _verifyTaskLines(Object? raw) {
  if (raw is! List) return const [];
  final out = <String>[];
  for (final item in raw) {
    if (item is Map) {
      final id = _strOf(item['planTaskId']);
      final title = _strOf(item['title']);
      final status = _strOf(item['status']);
      final head = [id, title].where((s) => s.isNotEmpty).join(' · ');
      final line = status.isEmpty ? head : '$head ($status)';
      if (line.isNotEmpty) out.add(line);
    } else if (item != null) {
      final s = item.toString().trim();
      if (s.isNotEmpty) out.add(s);
    }
  }
  return out;
}

/// Payload của sự kiện `verify_requested`.
class PmEventVerifyRequestedPayload {
  const PmEventVerifyRequestedPayload({
    this.round = 0,
    this.maxVerifyRounds = 0,
    this.tasks = const [],
    this.filesModified = const [],
    this.verificationSteps = const [],
    this.failedTasks = const [],
  });

  final int round;
  final int maxVerifyRounds;
  final List<String> tasks;
  final List<String> filesModified;
  final List<String> verificationSteps;
  final List<String> failedTasks;

  factory PmEventVerifyRequestedPayload.fromJson(Map<String, dynamic> json) =>
      PmEventVerifyRequestedPayload(
        round: _intOf(json['round']),
        maxVerifyRounds: _intOf(json['maxVerifyRounds']),
        tasks: _verifyTaskLines(json['tasks']),
        filesModified: _stringListOf(json['filesModified']),
        verificationSteps: _stringListOf(json['verificationSteps']),
        failedTasks: _stringListOf(json['failedTasks']),
      );
}

/// Payload của sự kiện `plan_closed`.
class PmEventPlanClosedPayload {
  const PmEventPlanClosedPayload({
    this.verdict = '',
    this.notes = '',
    this.failedTasks = const [],
  });

  final String verdict;
  final String notes;
  final List<String> failedTasks;

  factory PmEventPlanClosedPayload.fromJson(Map<String, dynamic> json) =>
      PmEventPlanClosedPayload(
        verdict: _strOf(json['verdict']),
        notes: _strOf(json['notes']),
        failedTasks: _stringListOf(json['failedTasks']),
      );
}

/// Payload của sự kiện `coordinator_changed`.
class PmEventCoordinatorChangedPayload {
  const PmEventCoordinatorChangedPayload({
    this.from = '',
    this.to = '',
    this.reason = '',
  });

  final String from;
  final String to;
  final String reason;

  factory PmEventCoordinatorChangedPayload.fromJson(
    Map<String, dynamic> json,
  ) => PmEventCoordinatorChangedPayload(
    from: _strOf(json['from']),
    to: _strOf(json['to']),
    reason: _strOf(json['reason']),
  );
}

/// Kết quả gọi `POST /api/delegation/coordinator/switch`.
class CoordinatorSwitchResult {
  const CoordinatorSwitchResult({
    required this.ok,
    this.conversationId = '',
    this.model = '',
    this.plan,
    this.stopped = false,
    this.duplicate = false,
    this.error,
  });

  final bool ok;
  final String conversationId;
  final String model;
  final PmPlan? plan;
  final bool stopped;
  final bool duplicate;
  final String? error;
}

/// Một sự kiện trong vòng lặp điều phối PM (`pm:event`, `GET /api/delegation/events`, bước `PM_EVENT`).
/// Parse an toàn mọi payload và bỏ qua field lạ.
class PmEvent {
  const PmEvent({
    required this.seq,
    required this.parentConversationId,
    required this.planId,
    required this.kind,
    this.taskId = '',
    this.createdAt = '',
    this.payload = const {},
  });

  final int seq;
  final String parentConversationId;
  final String planId;
  final String kind;
  final String taskId;
  final String createdAt;
  final Map<String, dynamic> payload;

  DateTime? get createdAtTime =>
      createdAt.trim().isEmpty ? null : DateTime.tryParse(createdAt.trim());

  String get kindLabel => pmEventKindLabel(kind);

  String get planTaskId {
    final fromPayload = _strOf(payload['planTaskId']);
    if (fromPayload.isNotEmpty) return fromPayload;
    return taskId;
  }

  PmEventTaskCompletedPayload get taskCompleted =>
      PmEventTaskCompletedPayload.fromJson(payload);

  PmEventTaskFailedPayload get taskFailed =>
      PmEventTaskFailedPayload.fromJson(payload);

  PmEventDecisionRequiredPayload get decisionRequired =>
      PmEventDecisionRequiredPayload.fromJson(payload);

  PmEventVerifyRequestedPayload get verifyRequested =>
      PmEventVerifyRequestedPayload.fromJson(payload);

  PmEventPlanClosedPayload get planClosed =>
      PmEventPlanClosedPayload.fromJson(payload);

  PmEventCoordinatorChangedPayload get coordinatorChanged =>
      PmEventCoordinatorChangedPayload.fromJson(payload);

  /// Nhãn tiếng Việt gọn dùng trong dòng sự kiện chat và nhật ký sự kiện.
  String get displayLabel {
    switch (kind) {
      case 'health_check':
        final running = _intOf(payload['runningCount']);
        final stalled = _stringListOf(payload['stalledTasks']);
        return stalled.isEmpty
            ? 'Kiểm tra sức khỏe task: $running đang chạy, bình thường'
            : 'Kiểm tra sức khỏe task: $running đang chạy, ${stalled.length} nghi đứng (${stalled.join(', ')})';
      case 'plan_approved':
        return 'Đã duyệt kế hoạch';
      case 'plan_rejected':
        final reason = _strOf(payload['reason']).trim();
        return reason.isEmpty
            ? 'Đã từ chối kế hoạch'
            : 'Đã từ chối kế hoạch: $reason';
      case 'task_started':
        final tid = planTaskId;
        final model = shortPmModelName(_strOf(payload['model']));
        return [
          if (tid.isNotEmpty) '$tid bắt đầu' else 'Task bắt đầu',
          if (model.isNotEmpty) model,
        ].join(' · ');
      case 'task_completed':
        final p = taskCompleted;
        final tid = p.planTaskId.isNotEmpty ? p.planTaskId : taskId;
        final model = shortPmModelName(p.model);
        final files = p.filesModified.isNotEmpty
            ? p.filesModified.length
            : (p.report?.filesChanged.length ?? 0);
        return [
          if (tid.isNotEmpty) '$tid xong' else 'Task xong',
          if (model.isNotEmpty) model,
          if (files > 0) '$files file',
        ].join(' · ');
      case 'task_failed':
        final p = taskFailed;
        final tid = p.planTaskId.isNotEmpty ? p.planTaskId : taskId;
        final fk = pmFailureKindLabel(p.failureKind);
        final prefix = tid.isNotEmpty ? '$tid lỗi' : 'Task lỗi';
        return '$prefix: $fk';
      case 'task_blocked':
        final tid = planTaskId;
        final fk = _strOf(payload['failureKind']);
        final prefix = tid.isNotEmpty ? '$tid bị chặn' : 'Task bị chặn';
        return fk.isEmpty ? prefix : '$prefix: ${pmFailureKindLabel(fk)}';
      case 'task_fallback':
        final tid = planTaskId;
        final from = shortPmModelName(
          _strOf(payload['from']).isNotEmpty
              ? _strOf(payload['from'])
              : _strOf(payload['fromModel']).isNotEmpty
              ? _strOf(payload['fromModel'])
              : _strOf(payload['oldModel']),
        );
        final to = shortPmModelName(
          _strOf(payload['to']).isNotEmpty
              ? _strOf(payload['to'])
              : _strOf(payload['toModel']).isNotEmpty
              ? _strOf(payload['toModel'])
              : _strOf(payload['model']),
        );
        final prefix = tid.isNotEmpty
            ? '$tid chuyển model'
            : 'Chuyển model dự phòng';
        if (from.isNotEmpty && to.isNotEmpty) return '$prefix: $from → $to';
        if (to.isNotEmpty) return '$prefix: $to';
        return prefix;
      case 'task_cancelled':
        final tid = planTaskId;
        return tid.isNotEmpty ? '$tid đã hủy' : 'Task đã hủy';
      case 'task_superseded':
        final tid = planTaskId;
        return tid.isNotEmpty ? '$tid đã thay thế' : 'Task đã thay thế';
      case 'task_skipped':
        final tid = planTaskId;
        return tid.isNotEmpty ? '$tid đã bỏ qua' : 'Task đã bỏ qua';
      case 'decision_required':
        final count = decisionRequired.pending.length;
        return count > 0
            ? 'Đang chờ model chính quyết định ($count task)'
            : 'Đang chờ model chính quyết định';
      case 'verify_requested':
        final p = verifyRequested;
        if (p.round > 0 && p.maxVerifyRounds > 0) {
          return 'Đang kiểm chứng · vòng ${p.round}/${p.maxVerifyRounds}';
        }
        if (p.round > 0) return 'Đang kiểm chứng · vòng ${p.round}';
        return 'Đang kiểm chứng';
      case 'plan_closed':
        final p = planClosed;
        return 'Đã đóng kế hoạch · ${pmVerdictLabel(p.verdict)}';
      case 'coordinator_changed':
        final p = coordinatorChanged;
        final from = shortPmModelName(p.from);
        final to = shortPmModelName(p.to);
        if (from.isNotEmpty && to.isNotEmpty) {
          return 'Đổi điều phối viên: $from → $to';
        }
        if (to.isNotEmpty) return 'Đổi điều phối viên: $to';
        return 'Đổi điều phối viên';
      default:
        return kindLabel;
    }
  }

  factory PmEvent.fromJson(Map<String, dynamic> json) => PmEvent(
    seq: _intOf(json['seq']),
    parentConversationId: _strOf(json['parentConversationId']),
    planId: _strOf(json['planId']),
    kind: _strOf(json['kind']),
    taskId: _strOf(json['taskId']),
    createdAt: _strOf(json['createdAt']),
    payload: _mapOf(json['payload']),
  );

  /// Giải mã nội dung JSON mảng sự kiện của bước `PM_EVENT`.
  /// Không ném ngoại lệ; lỗi trả thông báo tiếng Việt.
  static ({List<PmEvent> events, String? error}) parseListFromJson(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return (events: const <PmEvent>[], error: null);
    }
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is List) {
        final events = <PmEvent>[];
        for (final item in decoded) {
          if (item is Map) {
            events.add(PmEvent.fromJson(Map<String, dynamic>.from(item)));
          }
        }
        return (events: events, error: null);
      }
      if (decoded is Map) {
        return (
          events: [PmEvent.fromJson(Map<String, dynamic>.from(decoded))],
          error: null,
        );
      }
      return (
        events: const <PmEvent>[],
        error: 'Dữ liệu sự kiện PM không đúng định dạng mảng JSON.',
      );
    } catch (_) {
      return (
        events: const <PmEvent>[],
        error: 'Không đọc được dữ liệu sự kiện PM.',
      );
    }
  }
}

/// Phản hồi từ `GET /api/delegation/events?parentId=&afterSeq=0&timeoutSecs=0`.
class PmEventsResponse {
  const PmEventsResponse({
    required this.ok,
    this.events = const [],
    this.nextSeq = 0,
    this.error,
  });

  final bool ok;
  final List<PmEvent> events;
  final int nextSeq;
  final String? error;
}
