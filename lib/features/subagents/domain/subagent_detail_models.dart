import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/server_files/presentation/server_file_browser_sheet.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/subagents/domain/subagent_model_parser.dart';

/// Trạng thái stream trực tiếp (live text + live thinking) của sub-agent.
class SubagentLiveState {
  const SubagentLiveState({
    required this.isRunning,
    this.activeStepType = '',
    this.streamingText = '',
    this.thinkingText = '',
    this.thinkingTokens = 0,
    this.error = '',
    this.model = '',
  });

  final bool isRunning;
  final String activeStepType;
  final String streamingText;
  final String thinkingText;
  final int thinkingTokens;
  final String error;
  final String model;

  bool get hasVisibleOutput =>
      streamingText.trim().isNotEmpty || thinkingText.trim().isNotEmpty;

  factory SubagentLiveState.fromJson(Map<String, dynamic> json) =>
      SubagentLiveState(
        isRunning: json['isRunning'] == true,
        activeStepType: '${json['activeStepType'] ?? ''}',
        streamingText: '${json['streamingText'] ?? ''}',
        thinkingText: '${json['thinkingText'] ?? ''}',
        thinkingTokens: (json['thinkingTokens'] as num?)?.toInt() ?? 0,
        error: '${json['error'] ?? ''}',
        model: '${json['model'] ?? ''}',
      );

  factory SubagentLiveState.fromPmChildStream(PmChildStream s) =>
      SubagentLiveState(
        isRunning: s.isRunning,
        activeStepType: s.activeStepType,
        streamingText: s.streamingText,
        thinkingText: s.thinkingText,
        thinkingTokens: s.thinkingTokens,
        error: s.error,
        model: s.model,
      );

  factory SubagentLiveState.fromChatStream(ChatTurnStreamState s) =>
      SubagentLiveState(
        isRunning: s.isRunning,
        activeStepType: s.activeStepType,
        streamingText: s.streamingText,
        thinkingText: s.thinkingText,
        thinkingTokens: s.thinkingTokens,
        error: s.error,
        model: s.model,
      );
}

/// Ngữ cảnh PM Plan gắn với sub-agent (khi sub-agent là một task trong sơ đồ phân rã PM).
class SubagentPmContext {
  const SubagentPmContext({
    required this.planId,
    required this.planTaskId,
    this.planStatus = '',
    this.wave = 0,
    this.estimatedComplexity = 'medium',
    this.priorityRank,
    this.scopeFiles = const [],
    this.dependsOn = const [],
    this.acceptanceCriteria = const [],
    this.retriesUsed = 0,
  });

  final String planId;
  final String planTaskId;
  final String planStatus;
  final int wave;
  final String estimatedComplexity;
  final int? priorityRank;
  final List<String> scopeFiles;
  final List<String> dependsOn;
  final List<String> acceptanceCriteria;
  final int retriesUsed;

  String get complexityLabel => switch (estimatedComplexity) {
        'small' => 'Nhỏ',
        'large' => 'Lớn',
        _ => 'Vừa',
      };

  factory SubagentPmContext.fromJson(Map<String, dynamic> json) =>
      SubagentPmContext(
        planId: '${json['planId'] ?? ''}',
        planTaskId: '${json['planTaskId'] ?? ''}',
        planStatus: '${json['planStatus'] ?? ''}',
        wave: (json['wave'] as num?)?.toInt() ?? 0,
        estimatedComplexity: '${json['estimatedComplexity'] ?? 'medium'}',
        priorityRank: (json['priorityRank'] as num?)?.toInt(),
        scopeFiles:
            (json['scopeFiles'] as List?)?.map((e) => '$e').toList() ??
            const [],
        dependsOn:
            (json['dependsOn'] as List?)?.map((e) => '$e').toList() ?? const [],
        acceptanceCriteria:
            (json['acceptanceCriteria'] as List?)?.map((e) => '$e').toList() ??
            const [],
        retriesUsed: (json['retriesUsed'] as num?)?.toInt() ?? 0,
      );

  factory SubagentPmContext.fromPmPlanTask(PmPlan plan, PmPlanTask task) =>
      SubagentPmContext(
        planId: plan.planId,
        planTaskId: task.id,
        planStatus: plan.status,
        wave: task.wave,
        estimatedComplexity: task.estimatedComplexity,
        priorityRank: task.priorityRank,
        scopeFiles: task.scopeFiles,
        dependsOn: task.dependsOn,
        acceptanceCriteria: task.acceptanceCriteria,
        retriesUsed: task.retriesUsed,
      );
}

/// Dữ liệu hợp nhất duy nhất cho `SubagentDetailSheet`, tổng hợp từ `SubagentLane`, `PmPlanTask`,
/// `GET /api/subagent/detail` và các sự kiện realtime (`delegation:stream`, `pm:plan:update`, `session:update`).
class SubagentDetail {
  const SubagentDetail({
    required this.id,
    required this.name,
    required this.status,
    this.taskId = '',
    this.childConversationId = '',
    this.parentId = '',
    this.rootConversationId = '',
    this.role = '',
    this.targetRepo = '',
    this.isDelegated = false,
    this.isRoot = false,
    this.depth = 0,
    this.provider = '',
    this.assignedModel = '',
    this.requestedModel = '',
    this.executedModel = '',
    this.reasoningEffort = '',
    this.prompt = '',
    this.currentActionText = '',
    this.currentToolName = '',
    this.startedAt,
    this.updatedAt,
    this.finishedAt,
    this.totalInputTokens = 0,
    this.totalOutputTokens = 0,
    this.totalCacheTokens = 0,
    this.contextTokens = 0,
    this.totalSteps = 0,
    this.steps = const [],
    this.filesTouched = const [],
    this.fallbackAttempts = 0,
    this.fallbackHistory = const [],
    this.summary = '',
    this.error = '',
    this.live,
    this.pmContext,
  });

  final String id;
  final String taskId;
  final String childConversationId;
  final String parentId;
  final String rootConversationId;
  final String name;
  final String role;
  final String targetRepo;
  final AgentStatus status;
  final bool isDelegated;
  final bool isRoot;
  final int depth;
  final String provider;
  final String assignedModel;
  final String requestedModel;
  final String executedModel;
  final String reasoningEffort;
  final String prompt;
  final String currentActionText;
  final String currentToolName;
  final DateTime? startedAt;
  final DateTime? updatedAt;
  final DateTime? finishedAt;
  final int totalInputTokens;
  final int totalOutputTokens;
  final int totalCacheTokens;
  final int contextTokens;
  final int totalSteps;
  final List<AgentStep> steps;
  final List<FileTouchRecord> filesTouched;
  final int fallbackAttempts;
  final List<String> fallbackHistory;
  final String summary;
  final String error;
  final SubagentLiveState? live;
  final SubagentPmContext? pmContext;

  bool get isRunning =>
      status == AgentStatus.running || (live?.isRunning == true);

  bool get isPlanned =>
      pmContext != null &&
      status == AgentStatus.waiting &&
      taskId.isEmpty &&
      steps.isEmpty;

  /// Tổng token thực thi: ưu tiên từ server, fallback cộng các bước.
  int get totalTokens {
    final sum = totalInputTokens + totalOutputTokens;
    if (sum > 0) return sum;
    return steps.fold<int>(0, (acc, s) => acc + s.inputTokens + s.outputTokens);
  }

  /// Model hiển thị tốt nhất (ưu tiên model được giao -> model thực tế -> model bước gần nhất -> model yêu cầu).
  String get bestRawModel {
    if (assignedModel.trim().isNotEmpty) return assignedModel.trim();
    if (executedModel.trim().isNotEmpty) return executedModel.trim();
    for (final s in steps.reversed) {
      if (s.model.trim().isNotEmpty) return s.model.trim();
    }
    if (requestedModel.trim().isNotEmpty) return requestedModel.trim();
    if (live?.model.trim().isNotEmpty == true) return live!.model.trim();
    return '';
  }

  SubagentModelInfo get modelInfo => parseSubagentModelInfo(
        rawModel: bestRawModel,
        explicitEffort: reasoningEffort,
        fallbackProvider: provider,
      );

  List<GroupedFileChange> get groupedFiles =>
      GroupedFileChange.groupRecords(filesTouched);

  /// Thời lượng chạy: nếu đang chạy thì tính đến `now`, đã kết thúc thì tính đến `finishedAt`/`updatedAt`.
  Duration? elapsedAt(DateTime now) {
    final start =
        startedAt ?? (steps.isNotEmpty ? steps.first.createdAt : null);
    if (start == null) return null;
    final end = isRunning
        ? now
        : (finishedAt ??
              updatedAt ??
              (steps.isNotEmpty ? steps.last.createdAt : null));
    if (end == null) return null;
    final diff = end.difference(start);
    return diff.isNegative ? Duration.zero : diff;
  }

  /// Trạng thái tiếng Việt hiển thị trên pill.
  String get statusLabel {
    if (isPlanned) {
      return pmTaskStatusLabel('planned', planStatus: pmContext?.planStatus)
          .toUpperCase();
    }
    return status.label;
  }

  SubagentDetail copyWith({
    AgentStatus? status,
    String? taskId,
    String? childConversationId,
    String? targetRepo,
    String? provider,
    String? assignedModel,
    String? executedModel,
    String? reasoningEffort,
    String? prompt,
    String? currentActionText,
    String? currentToolName,
    DateTime? startedAt,
    DateTime? updatedAt,
    DateTime? finishedAt,
    int? totalInputTokens,
    int? totalOutputTokens,
    int? totalCacheTokens,
    int? contextTokens,
    int? totalSteps,
    List<AgentStep>? steps,
    List<FileTouchRecord>? filesTouched,
    String? summary,
    String? error,
    SubagentLiveState? live,
    bool clearLive = false,
    SubagentPmContext? pmContext,
  }) => SubagentDetail(
        id: id,
        taskId: taskId ?? this.taskId,
        childConversationId: childConversationId ?? this.childConversationId,
        parentId: parentId,
        rootConversationId: rootConversationId,
        name: name,
        role: role,
        targetRepo: targetRepo ?? this.targetRepo,
        status: status ?? this.status,
        isDelegated: isDelegated,
        isRoot: isRoot,
        depth: depth,
        provider: provider ?? this.provider,
        assignedModel: assignedModel ?? this.assignedModel,
        requestedModel: requestedModel,
        executedModel: executedModel ?? this.executedModel,
        reasoningEffort: reasoningEffort ?? this.reasoningEffort,
        prompt: prompt ?? this.prompt,
        currentActionText: currentActionText ?? this.currentActionText,
        currentToolName: currentToolName ?? this.currentToolName,
        startedAt: startedAt ?? this.startedAt,
        updatedAt: updatedAt ?? this.updatedAt,
        finishedAt: finishedAt ?? this.finishedAt,
        totalInputTokens: totalInputTokens ?? this.totalInputTokens,
        totalOutputTokens: totalOutputTokens ?? this.totalOutputTokens,
        totalCacheTokens: totalCacheTokens ?? this.totalCacheTokens,
        contextTokens: contextTokens ?? this.contextTokens,
        totalSteps: totalSteps ?? this.totalSteps,
        steps: steps ?? this.steps,
        filesTouched: filesTouched ?? this.filesTouched,
        fallbackAttempts: fallbackAttempts,
        fallbackHistory: fallbackHistory,
        summary: summary ?? this.summary,
        error: error ?? this.error,
        live: clearLive ? null : (live ?? this.live),
        pmContext: pmContext ?? this.pmContext,
      );

  /// Khởi tạo nhanh từ [SubagentLane] (hiện tức thì ngay khung hình đầu trước khi GET đối soát về).
  factory SubagentDetail.fromLane(
    SubagentLane lane, {
    String rootConversationId = '',
    bool isRoot = false,
  }) {
    final files = [
      for (final path in lane.filesModified)
        FileTouchRecord(
          path: path,
          action: 'EDIT',
          repo: lane.targetRepo,
          agentName: lane.name,
          stepIndex: lane.currentStepIndex,
          timestamp: lane.lastUpdated ?? DateTime.now(),
        ),
    ];
    final stepModel = lane.steps.reversed
        .map((s) => s.model)
        .firstWhere((m) => m.isNotEmpty, orElse: () => '');
    return SubagentDetail(
      id: lane.id,
      taskId: lane.taskId,
      childConversationId: lane.childConversationId,
      parentId: lane.parentId,
      rootConversationId: rootConversationId,
      name: lane.name.isNotEmpty ? lane.name : lane.id,
      role: lane.role,
      targetRepo: lane.targetRepo,
      status: lane.status,
      isDelegated: lane.isDelegated,
      isRoot: isRoot,
      depth: lane.depth,
      provider: lane.memberSource,
      assignedModel: lane.assignedModel,
      executedModel: stepModel,
      reasoningEffort: lane.reasoningEffort,
      prompt: lane.promptBrief,
      currentActionText: lane.currentActionText,
      currentToolName: lane.currentToolName,
      startedAt: lane.effectiveStartedAt,
      updatedAt: lane.lastUpdated,
      totalInputTokens: lane.totalInputTokens,
      totalOutputTokens: lane.totalOutputTokens,
      totalCacheTokens: lane.totalCacheTokens,
      contextTokens: lane.contextTokens,
      totalSteps: lane.totalSteps > 0 ? lane.totalSteps : lane.steps.length,
      steps: lane.steps,
      filesTouched: files,
      fallbackAttempts: lane.fallbackAttempts,
      fallbackHistory: lane.fallbackHistory,
      summary: lane.summary,
      error: lane.error,
    );
  }

  /// Khởi tạo nhanh từ [PmPlanTask] trên Sơ đồ phân rã PM hoặc Banner PM.
  factory SubagentDetail.fromPmTask(
    PmPlan plan,
    PmPlanTask task, {
    SubagentLane? matchingLane,
    PmChildStream? initialLive,
  }) {
    final baseFiles = matchingLane != null && matchingLane.filesModified.isNotEmpty
        ? matchingLane.filesModified
        : task.filesModified;
    final repoName =
        plan.projectPath.split('/').where((s) => s.isNotEmpty).lastOrNull ?? '';
    final files = [
      for (final path in baseFiles)
        FileTouchRecord(
          path: path,
          action: 'EDIT',
          repo: repoName,
          agentName: '${task.id} · ${task.title}',
          stepIndex: matchingLane?.currentStepIndex ?? 0,
          timestamp:
              matchingLane?.lastUpdated ??
              DateTime.tryParse(plan.updatedAt) ??
              DateTime.now(),
        ),
    ];
    final assignedModel = task.assignedModel.isNotEmpty
        ? task.assignedModel
        : (matchingLane?.assignedModel ?? '');
    return SubagentDetail(
      id: task.childConversationId.isNotEmpty
          ? task.childConversationId
          : (task.taskId.isNotEmpty ? task.taskId : '${plan.planId}:${task.id}'),
      taskId: task.taskId,
      childConversationId: task.childConversationId,
      parentId: plan.parentConversationId,
      rootConversationId: plan.rootConversationId,
      name: '${task.id} · ${task.title}',
      role: task.role,
      targetRepo: repoName,
      status: matchingLane?.status ?? AgentStatus.fromName(task.status),
      isDelegated: true,
      depth: matchingLane?.depth ?? 1,
      assignedModel: assignedModel,
      requestedModel: task.requestedModel,
      reasoningEffort: matchingLane?.reasoningEffort ?? '',
      prompt: task.prompt,
      currentActionText: matchingLane?.currentActionText ?? '',
      currentToolName: matchingLane?.currentToolName ?? '',
      startedAt: matchingLane?.effectiveStartedAt,
      updatedAt:
          matchingLane?.lastUpdated ?? DateTime.tryParse(plan.updatedAt),
      totalInputTokens: matchingLane?.totalInputTokens ?? 0,
      totalOutputTokens: matchingLane?.totalOutputTokens ?? 0,
      totalCacheTokens: matchingLane?.totalCacheTokens ?? 0,
      contextTokens: matchingLane?.contextTokens ?? 0,
      totalSteps: matchingLane != null
          ? (matchingLane.totalSteps > 0
                ? matchingLane.totalSteps
                : matchingLane.steps.length)
          : 0,
      steps: matchingLane?.steps ?? const [],
      filesTouched: files,
      fallbackAttempts: task.fallbackAttempts > 0
          ? task.fallbackAttempts
          : (matchingLane?.fallbackAttempts ?? 0),
      fallbackHistory: matchingLane?.fallbackHistory ?? const [],
      summary: task.summary.isNotEmpty
          ? task.summary
          : (matchingLane?.summary ?? ''),
      error: task.error.isNotEmpty ? task.error : (matchingLane?.error ?? ''),
      live: initialLive != null
          ? SubagentLiveState.fromPmChildStream(initialLive)
          : null,
      pmContext: SubagentPmContext.fromPmPlanTask(plan, task),
    );
  }

  /// Khởi tạo thống nhất cho Coordinator (luồng chính của hội thoại, gọi từ TaskPanel hoặc AgentMap).
  factory SubagentDetail.fromCoordinator({
    ConversationSession? session,
    ChatTurnStreamState? activeStream,
    String selectedModel = '',
    String projectPath = '',
    String title = 'Coordinator',
    String role = '',
    List<AgentStep>? stepsOverride,
    AgentStatus? statusOverride,
    String promptOverride = '',
  }) {
    final steps = stepsOverride ?? session?.steps ?? const <AgentStep>[];
    final convId = session != null && session.id.isNotEmpty
        ? session.id
        : (activeStream?.conversationId ?? '');
    final resolvedPath = (activeStream != null &&
            activeStream.projectPath.isNotEmpty)
        ? activeStream.projectPath
        : (session != null && session.projectPath.isNotEmpty)
        ? session.projectPath
        : projectPath;
    final repoName = (session != null && session.projectName.isNotEmpty)
        ? session.projectName
        : (resolvedPath
                  .split('/')
                  .where((s) => s.isNotEmpty)
                  .lastOrNull ??
              resolvedPath);

    final streamModel = activeStream?.model.trim() ?? '';
    final sessionModel = session != null
        ? (session.contextModel.trim().isNotEmpty
              ? session.contextModel.trim()
              : session.selectedModel.trim())
        : '';
    final stepModel = steps.reversed
        .map((s) => s.model.trim())
        .firstWhere((m) => m.isNotEmpty, orElse: () => '');
    final assignedModel = streamModel.isNotEmpty
        ? streamModel
        : (sessionModel.isNotEmpty ? sessionModel : selectedModel.trim());
    final provider = (activeStream != null && activeStream.provider.isNotEmpty)
        ? activeStream.provider
        : (session?.source ?? '');

    String reasoningEffort = '';
    if (session != null) {
      for (final lane in session.subagentLanes) {
        if (lane.id == 'Coordinator' && lane.reasoningEffort.isNotEmpty) {
          reasoningEffort = lane.reasoningEffort;
          break;
        }
      }
    }

    String latestUserPrompt = '';
    for (final step in steps.reversed) {
      if (step.type == 'USER_INPUT' && step.content.trim().isNotEmpty) {
        latestUserPrompt = step.content.trim();
        break;
      }
    }
    final prompt = promptOverride.trim().isNotEmpty
        ? promptOverride.trim()
        : (activeStream != null && activeStream.userPrompt.trim().isNotEmpty)
        ? activeStream.userPrompt.trim()
        : (latestUserPrompt.isNotEmpty
              ? latestUserPrompt
              : (session?.title ?? ''));

    final isStreamRunning = activeStream != null && activeStream.isRunning;
    final status =
        statusOverride ??
        (isStreamRunning
            ? AgentStatus.running
            : (session?.status ?? AgentStatus.idle));

    final currentAction = isStreamRunning
        ? switch (activeStream.activeStepType) {
            'thinking' => 'Đang suy luận…',
            'background_wait' => 'Đang chờ tác vụ nền…',
            'tool' || 'tool_call' => 'Đang gọi công cụ…',
            _ => steps.isNotEmpty && steps.last.vietnameseTitle.isNotEmpty
                ? steps.last.vietnameseTitle
                : 'Đang phản hồi…',
          }
        : '';

    return SubagentDetail(
      id: convId.isNotEmpty ? convId : title,
      rootConversationId: convId,
      name: title,
      role: role.isNotEmpty ? role : (session?.title ?? ''),
      targetRepo: repoName,
      status: status,
      isRoot: true,
      provider: provider,
      assignedModel: assignedModel,
      executedModel: stepModel.isNotEmpty ? stepModel : streamModel,
      reasoningEffort: reasoningEffort,
      prompt: prompt,
      currentActionText: currentAction,
      startedAt: isStreamRunning ? activeStream.startedAt : session?.createdAt,
      updatedAt: session?.updatedAt ?? activeStream?.startedAt,
      totalInputTokens: session?.totalInputTokens ?? 0,
      totalOutputTokens: session?.totalOutputTokens ?? 0,
      totalCacheTokens: session?.totalCacheTokens ?? 0,
      contextTokens: session?.contextTokens ?? 0,
      totalSteps: steps.length,
      steps: steps,
      filesTouched: session?.filesTouched ?? const [],
      error: activeStream?.error ?? '',
      live: isStreamRunning
          ? SubagentLiveState.fromChatStream(activeStream)
          : null,
    );
  }

  /// Giải mã JSON từ `GET /api/subagent/detail`.
  factory SubagentDetail.fromJson(Map<String, dynamic> json) {
    final rawSteps = json['steps'];
    final steps = <AgentStep>[];
    if (rawSteps is List) {
      for (final item in rawSteps) {
        if (item is Map) {
          steps.add(AgentStep.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    final rawFiles = json['filesTouched'];
    final files = <FileTouchRecord>[];
    if (rawFiles is List) {
      for (final item in rawFiles) {
        if (item is Map) {
          files.add(FileTouchRecord.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    final rawLive = json['live'];
    final rawPm = json['pmContext'];
    return SubagentDetail(
      id: '${json['id'] ?? ''}',
      taskId: '${json['taskId'] ?? ''}',
      childConversationId: '${json['childConversationId'] ?? ''}',
      parentId: '${json['parentId'] ?? ''}',
      rootConversationId: '${json['rootConversationId'] ?? ''}',
      name: '${json['name'] ?? ''}',
      role: '${json['role'] ?? ''}',
      targetRepo: '${json['targetRepo'] ?? ''}',
      status: AgentStatus.fromName(json['status'] as String?),
      isDelegated: json['isDelegated'] == true,
      depth: (json['depth'] as num?)?.toInt() ?? 0,
      provider: '${json['provider'] ?? ''}',
      assignedModel: '${json['assignedModel'] ?? ''}',
      requestedModel: '${json['requestedModel'] ?? ''}',
      executedModel: '${json['executedModel'] ?? ''}',
      reasoningEffort: '${json['reasoningEffort'] ?? ''}',
      prompt: '${json['prompt'] ?? ''}',
      currentActionText: '${json['currentActionText'] ?? ''}',
      currentToolName: '${json['currentToolName'] ?? ''}',
      startedAt: DateTime.tryParse('${json['startedAt'] ?? ''}'),
      updatedAt: DateTime.tryParse('${json['updatedAt'] ?? ''}'),
      finishedAt: DateTime.tryParse('${json['finishedAt'] ?? ''}'),
      totalInputTokens: (json['totalInputTokens'] as num?)?.toInt() ?? 0,
      totalOutputTokens: (json['totalOutputTokens'] as num?)?.toInt() ?? 0,
      totalCacheTokens: (json['totalCacheTokens'] as num?)?.toInt() ?? 0,
      contextTokens: (json['contextTokens'] as num?)?.toInt() ?? 0,
      totalSteps: (json['totalSteps'] as num?)?.toInt() ?? steps.length,
      steps: steps,
      filesTouched: files,
      fallbackAttempts: (json['fallbackAttempts'] as num?)?.toInt() ?? 0,
      fallbackHistory:
          (json['fallbackHistory'] as List?)?.map((e) => '$e').toList() ??
          const [],
      summary: '${json['summary'] ?? ''}',
      error: '${json['error'] ?? ''}',
      live: rawLive is Map
          ? SubagentLiveState.fromJson(Map<String, dynamic>.from(rawLive))
          : null,
      pmContext: rawPm is Map
          ? SubagentPmContext.fromJson(Map<String, dynamic>.from(rawPm))
          : null,
    );
  }
}

/// Tham số đầu vào hợp nhất để mở `SubagentDetailSheet` từ mọi màn hình.
class SubagentDetailSource {
  const SubagentDetailSource({
    required this.initial,
    this.sessionReader,
    this.planId = '',
    this.planTaskId = '',
    this.parentConversationId = '',
  });

  final SubagentDetail initial;
  final ConversationSession? Function()? sessionReader;
  final String planId;
  final String planTaskId;
  final String parentConversationId;

  factory SubagentDetailSource.lane(
    SubagentLane lane, {
    ConversationSession? Function()? sessionReader,
    String parentConversationId = '',
    bool isRoot = false,
  }) {
    final parentId = parentConversationId.isNotEmpty
        ? parentConversationId
        : (sessionReader?.call()?.id ?? '');
    return SubagentDetailSource(
      initial: SubagentDetail.fromLane(
        lane,
        rootConversationId: parentId,
        isRoot: isRoot,
      ),
      sessionReader: sessionReader,
      parentConversationId: parentId,
    );
  }

  factory SubagentDetailSource.pmTask({
    required PmPlan plan,
    required PmPlanTask task,
    ConversationSession? Function()? sessionReader,
    SubagentLane? matchingLane,
    PmChildStream? initialLive,
  }) {
    return SubagentDetailSource(
      initial: SubagentDetail.fromPmTask(
        plan,
        task,
        matchingLane: matchingLane,
        initialLive: initialLive,
      ),
      sessionReader: sessionReader,
      planId: plan.planId,
      planTaskId: task.id,
      parentConversationId: plan.rootConversationId.isNotEmpty
          ? plan.rootConversationId
          : plan.parentConversationId,
    );
  }

  factory SubagentDetailSource.coordinator({
    ConversationSession? session,
    ChatTurnStreamState? activeStream,
    ConversationSession? Function()? sessionReader,
    String selectedModel = '',
    String projectPath = '',
    String title = 'Coordinator',
    String role = '',
    List<AgentStep>? stepsOverride,
    AgentStatus? statusOverride,
    String promptOverride = '',
  }) {
    final parentId = session != null && session.id.isNotEmpty
        ? session.id
        : (activeStream?.conversationId ?? '');
    return SubagentDetailSource(
      initial: SubagentDetail.fromCoordinator(
        session: session,
        activeStream: activeStream,
        selectedModel: selectedModel,
        projectPath: projectPath,
        title: title,
        role: role,
        stepsOverride: stepsOverride,
        statusOverride: statusOverride,
        promptOverride: promptOverride,
      ),
      sessionReader: sessionReader,
      parentConversationId: parentId,
    );
  }
}
