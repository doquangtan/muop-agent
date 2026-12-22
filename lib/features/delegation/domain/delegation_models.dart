/// Mô hình dữ liệu điều phối đa model (PM Mode & Delegation).
library;

class DelegationModelRule {
  const DelegationModelRule({
    required this.model,
    this.enabled = true,
    this.roleHint = '',
    this.maxConcurrent = 2,
    this.skipWhenQuotaBelowPct,
  });

  final String model;
  final bool enabled;
  final String roleHint;
  final int maxConcurrent;
  final int? skipWhenQuotaBelowPct;

  String get providerLabel =>
      model.startsWith('claude-cli:') ? 'Claude' : 'agy';

  String get shortName {
    if (model.startsWith('claude-cli:')) {
      return model.substring('claude-cli:'.length);
    }
    if (model.startsWith('agy:')) {
      return model.substring('agy:'.length);
    }
    return model;
  }

  DelegationModelRule copyWith({
    String? model,
    bool? enabled,
    String? roleHint,
    int? maxConcurrent,
    int? skipWhenQuotaBelowPct,
    bool clearQuota = false,
  }) =>
      DelegationModelRule(
        model: model ?? this.model,
        enabled: enabled ?? this.enabled,
        roleHint: roleHint ?? this.roleHint,
        maxConcurrent: maxConcurrent ?? this.maxConcurrent,
        skipWhenQuotaBelowPct: clearQuota
            ? null
            : (skipWhenQuotaBelowPct ?? this.skipWhenQuotaBelowPct),
      );

  Map<String, dynamic> toJson() => {
        'model': model,
        'enabled': enabled,
        'roleHint': roleHint,
        'maxConcurrent': maxConcurrent,
        'skipWhenQuotaBelowPct': skipWhenQuotaBelowPct,
      };

  factory DelegationModelRule.fromJson(Map<String, dynamic> json) =>
      DelegationModelRule(
        model: '${json['model'] ?? ''}',
        enabled: json['enabled'] != false,
        roleHint: '${json['roleHint'] ?? ''}',
        maxConcurrent: (json['maxConcurrent'] as num?)?.toInt() ?? 2,
        skipWhenQuotaBelowPct:
            (json['skipWhenQuotaBelowPct'] as num?)?.toInt(),
      );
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
  });

  final bool enabled;
  final List<DelegationModelRule> models;
  final int maxDepth;
  final int maxSubagents;
  final int maxConcurrentTotal;
  final bool autoFallbackOnError;
  final bool autoApprovePlan;
  final int defaultTimeoutSecs;

  DelegationSettings copyWith({
    bool? enabled,
    List<DelegationModelRule>? models,
    int? maxDepth,
    int? maxSubagents,
    int? maxConcurrentTotal,
    bool? autoFallbackOnError,
    bool? autoApprovePlan,
    int? defaultTimeoutSecs,
  }) =>
      DelegationSettings(
        enabled: enabled ?? this.enabled,
        models: models ?? this.models,
        maxDepth: maxDepth ?? this.maxDepth,
        maxSubagents: maxSubagents ?? this.maxSubagents,
        maxConcurrentTotal: maxConcurrentTotal ?? this.maxConcurrentTotal,
        autoFallbackOnError: autoFallbackOnError ?? this.autoFallbackOnError,
        autoApprovePlan: autoApprovePlan ?? this.autoApprovePlan,
        defaultTimeoutSecs: defaultTimeoutSecs ?? this.defaultTimeoutSecs,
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
    return DelegationSettings(
      enabled: json['enabled'] != false,
      models: list,
      maxDepth: (json['maxDepth'] as num?)?.toInt() ?? 1,
      maxSubagents: (json['maxSubagents'] as num?)?.toInt() ?? 6,
      maxConcurrentTotal: (json['maxConcurrentTotal'] as num?)?.toInt() ?? 2,
      autoFallbackOnError: json['autoFallbackOnError'] != false,
      autoApprovePlan: json['autoApprovePlan'] == true,
      defaultTimeoutSecs: (json['defaultTimeoutSecs'] as num?)?.toInt() ?? 600,
    );
  }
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

  factory PmModeStatus.fromJson(Map<String, dynamic> json) => PmModeStatus(
        conversationId: '${json['conversationId'] ?? ''}',
        rootConversationId: '${json['rootConversationId'] ?? ''}',
        enabled: json['enabled'] == true,
        featureEnabled: json['featureEnabled'] != false,
        configuredModelCount:
            (json['configuredModelCount'] as num?)?.toInt() ?? 0,
        depth: (json['depth'] as num?)?.toInt() ?? 0,
        maxDepth: (json['maxDepth'] as num?)?.toInt() ?? 1,
        usedSubagents: (json['usedSubagents'] as num?)?.toInt() ?? 0,
        maxSubagents: (json['maxSubagents'] as num?)?.toInt() ?? 6,
        remainingSubagents: (json['remainingSubagents'] as num?)?.toInt() ?? 6,
        runningSubagents: (json['runningSubagents'] as num?)?.toInt() ?? 0,
        maxConcurrentTotal: (json['maxConcurrentTotal'] as num?)?.toInt() ?? 2,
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
    this.filesModified = const [],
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
  final List<String> filesModified;

  String get providerLabel =>
      assignedModel.startsWith('claude-cli:') ? 'Claude' : 'agy';

  String get shortModelName {
    if (assignedModel.startsWith('claude-cli:')) {
      return assignedModel.substring('claude-cli:'.length);
    }
    if (assignedModel.startsWith('agy:')) {
      return assignedModel.substring('agy:'.length);
    }
    return assignedModel.isEmpty ? 'auto' : assignedModel;
  }

  String get statusLabel => switch (status) {
        'planned' => 'Chờ duyệt',
        'queued' => 'Đang xếp hàng',
        'running' => 'Đang chạy',
        'completed' => 'Hoàn tất',
        'failed' => 'Thất bại',
        'cancelled' => 'Đã hủy',
        'interrupted' => 'Gián đoạn',
        _ => status,
      };

  String get complexityLabel => switch (estimatedComplexity) {
        'small' => 'Nhỏ',
        'large' => 'Lớn',
        _ => 'Vừa',
      };

  factory PmPlanTask.fromJson(Map<String, dynamic> json) => PmPlanTask(
        id: '${json['id'] ?? ''}',
        title: '${json['title'] ?? ''}',
        role: '${json['role'] ?? 'worker'}',
        preferredRoleHint: '${json['preferredRoleHint'] ?? ''}',
        requestedModel: '${json['requestedModel'] ?? ''}',
        assignedModel: '${json['assignedModel'] ?? ''}',
        priorityRank: (json['priorityRank'] as num?)?.toInt(),
        wave: (json['wave'] as num?)?.toInt() ?? 0,
        scopeFiles: (json['scopeFiles'] as List?)?.map((e) => '$e').toList() ??
            const [],
        dependsOn:
            (json['dependsOn'] as List?)?.map((e) => '$e').toList() ?? const [],
        prompt: '${json['prompt'] ?? ''}',
        acceptanceCriteria:
            (json['acceptanceCriteria'] as List?)?.map((e) => '$e').toList() ??
                const [],
        estimatedComplexity: '${json['estimatedComplexity'] ?? 'medium'}',
        status: '${json['status'] ?? 'planned'}',
        taskId: '${json['taskId'] ?? ''}',
        childConversationId: '${json['childConversationId'] ?? ''}',
        summary: '${json['summary'] ?? ''}',
        error: '${json['error'] ?? ''}',
        fallbackAttempts: (json['fallbackAttempts'] as num?)?.toInt() ?? 0,
        filesModified:
            (json['filesModified'] as List?)?.map((e) => '$e').toList() ??
                const [],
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
  final List<PmPlanTask> tasks;
  final String createdAt;
  final String updatedAt;

  bool get isPendingApproval => status == 'pending_approval';
  bool get isExecuting => status == 'executing' || status == 'approved';

  int get completedCount =>
      tasks.where((t) => t.status == 'completed').length;
  int get runningCount => tasks.where((t) => t.status == 'running').length;
  int get failedCount => tasks.where((t) => t.status == 'failed').length;

  String get statusLabel => switch (status) {
        'pending_approval' => 'Chờ duyệt',
        'approved' => 'Đã duyệt',
        'executing' => 'Đang thực thi $completedCount/${tasks.length}',
        'completed' => 'Hoàn tất $completedCount/${tasks.length}',
        'failed' => 'Có lỗi ($failedCount/${tasks.length})',
        'rejected' => 'Đã từ chối',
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
      planId: '${json['planId'] ?? ''}',
      rootConversationId: '${json['rootConversationId'] ?? ''}',
      parentConversationId: '${json['parentConversationId'] ?? ''}',
      projectPath: '${json['projectPath'] ?? ''}',
      goal: '${json['goal'] ?? ''}',
      assumptions:
          (json['assumptions'] as List?)?.map((e) => '$e').toList() ?? const [],
      verificationSteps:
          (json['verificationSteps'] as List?)?.map((e) => '$e').toList() ??
              const [],
      status: '${json['status'] ?? 'pending_approval'}',
      autoApproved: json['autoApproved'] == true,
      rejectReason: '${json['rejectReason'] ?? ''}',
      tasks: tasks,
      createdAt: '${json['createdAt'] ?? ''}',
      updatedAt: '${json['updatedAt'] ?? ''}',
    );
  }
}
