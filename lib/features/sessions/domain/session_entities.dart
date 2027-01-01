import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/interactions/domain/interaction_entities.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';

enum AgentWorkflowPhase {
  contractDiscovery(
    stepNumber: 1,
    title: 'Khảo sát & Chốt Contract',
    subtitle: 'Đọc cấu trúc code & thống nhất API / Socket.IO',
  ),
  parallelExecution(
    stepNumber: 2,
    title: 'Thực thi Song song (Server ↔ App)',
    subtitle: 'erp-server-agent & erp-app-agent đồng thời sửa code',
  ),
  crossVerification(
    stepNumber: 3,
    title: 'Đối soát & Kiểm thử Kép',
    subtitle: 'Chạy go build -v . & flutter analyze sạch lỗi 100%',
  ),
  completed(
    stepNumber: 4,
    title: 'Hoàn tất & Bàn giao',
    subtitle: 'Đồng bộ thành công cả Backend Go và Flutter App',
  );

  const AgentWorkflowPhase({
    required this.stepNumber,
    required this.title,
    required this.subtitle,
  });

  final int stepNumber;
  final String title;
  final String subtitle;

  static AgentWorkflowPhase fromName(String? name) {
    for (final v in AgentWorkflowPhase.values) {
      if (v.name == name) return v;
    }
    return AgentWorkflowPhase.contractDiscovery;
  }
}

enum AgentStatus {
  running('ĐANG CHẠY'),
  waiting('ĐANG CHỜ'),
  completed('HOÀN TẤT'),
  interrupted('BỊ GIÁN ĐOẠN'),
  cancelled('ĐÃ HỦY'),
  blocked('BỊ CHẶN'),
  error('LỖI'),
  idle('SẴN SÀNG');

  const AgentStatus(this.label);
  final String label;

  static AgentStatus fromName(String? name) {
    switch (name) {
      case 'interrupted':
        return AgentStatus.interrupted;
      case 'failed':
      case 'error':
        return AgentStatus.error;
      case 'cancelled':
        return AgentStatus.cancelled;
      case 'blocked':
        return AgentStatus.blocked;
      case 'queued':
      case 'waiting':
      case 'planned':
        return AgentStatus.waiting;
      case 'skipped':
      case 'superseded':
        return AgentStatus.completed;
    }
    for (final v in AgentStatus.values) {
      if (v.name == name) return v;
    }
    return AgentStatus.idle;
  }
}

class ToolCallInfo {
  const ToolCallInfo({
    required this.name,
    required this.args,
    required this.summaryLabel,
    this.targetPath,
    required this.repoTag,
    this.resultBrief = '',
    this.toolUseId = '',
    this.imageUrls = const [],
  });

  final String name;
  final Map<String, dynamic> args;
  final String summaryLabel;
  final String? targetPath;
  final String repoTag;
  final String resultBrief;
  final String toolUseId;

  /// Ảnh trong kết quả tool (server đọc từ transcript, còn xem được khi tệp gốc đã xóa).
  final List<String> imageUrls;

  Map<String, dynamic> toJson() => {
    'name': name,
    'args': args,
    'summaryLabel': summaryLabel,
    'targetPath': targetPath,
    'repoTag': repoTag,
    if (toolUseId.isNotEmpty) 'toolUseId': toolUseId,
    if (resultBrief.isNotEmpty) 'resultBrief': resultBrief,
    if (imageUrls.isNotEmpty) 'imageUrls': imageUrls,
  };

  factory ToolCallInfo.fromJson(Map<String, dynamic> json) {
    final rawArgs = json['args'];
    final parsedArgs = <String, dynamic>{};
    if (rawArgs is Map) {
      rawArgs.forEach((k, v) => parsedArgs['$k'] = v);
    }
    return ToolCallInfo(
      name: '${json['name'] ?? ''}',
      args: parsedArgs,
      summaryLabel: '${json['summaryLabel'] ?? ''}',
      targetPath: json['targetPath'] as String?,
      repoTag: '${json['repoTag'] ?? 'system'}',
      toolUseId: '${json['toolUseId'] ?? ''}',
      resultBrief: '${json['resultBrief'] ?? ''}',
      imageUrls:
          (json['imageUrls'] as List?)?.map((e) => '$e').toList() ?? const [],
    );
  }
}

/// Phần thời gian của một bước GENERIC agy. Bắt đầu tại AgentStep.createdAt.
class AgyToolResult {
  const AgyToolResult({
    this.toolUseId = '',
    this.completedAt,
    this.duration = '',
  });

  final String toolUseId;
  final DateTime? completedAt;
  final String duration;

  factory AgyToolResult.fromJson(Map<String, dynamic> json) => AgyToolResult(
    toolUseId: '${json['toolUseId'] ?? ''}',
    completedAt: DateTime.tryParse('${json['completedAt'] ?? ''}'),
    duration: '${json['duration'] ?? ''}',
  );

  Map<String, dynamic> toJson() => {
    if (toolUseId.isNotEmpty) 'toolUseId': toolUseId,
    if (completedAt != null) 'completedAt': completedAt!.toIso8601String(),
    if (duration.isNotEmpty) 'duration': duration,
  };
}

// Cache cũ có thể còn khối bàn giao sau khi server đã tách ngữ cảnh PM.
// Dùng cùng nội dung cho bong bóng và đối soát echo thiếu clientMessageId.
// Nhận cả thẻ mới `<muop-handoff-context ...>` lẫn dạng cũ `[Ngữ cảnh tiếp tục từ máy khác]`.
final _handoffOpenTag = RegExp(r'^<muop-handoff-context(?:\s[^>]*)?>');
final _handoffCloseTag = RegExp(r'\n</muop-handoff-context>(?:\r?\n|$)');
const _legacyHandoffStart = '[Ngữ cảnh tiếp tục từ máy khác]';
final _legacyHandoffEnd = RegExp(
  r'\n\[/Ngữ cảnh tiếp tục từ máy khác\](?:\r?\n|$)',
);

String _cleanPmHandoff(String text) {
  final raw = text.trimLeft();
  final String body;
  final RegExp endTag;
  final openMatch = _handoffOpenTag.firstMatch(raw);
  if (openMatch != null) {
    body = raw.substring(openMatch.end).trimLeft();
    endTag = _handoffCloseTag;
  } else if (raw.startsWith(_legacyHandoffStart)) {
    body = raw.substring(_legacyHandoffStart.length).trimLeft();
    endTag = _legacyHandoffEnd;
  } else {
    return text;
  }
  if (!body.startsWith('Cuộc hội thoại "') &&
      !body.startsWith(
        'Các lượt trao đổi mới vừa diễn ra ở conversation gốc',
      )) {
    return text;
  }
  final end = endTag.firstMatch(body);
  return end == null ? text : body.substring(end.end).trim();
}

class AgentStep {
  const AgentStep({
    required this.stepIndex,
    required this.source,
    required this.type,
    required this.status,
    required this.createdAt,
    required this.content,
    required this.thinking,
    required this.toolCalls,
    required this.inputTokens,
    required this.outputTokens,
    required this.cacheReadTokens,
    required this.agentName,
    required this.phase,
    required this.vietnameseTitle,
    required this.vietnameseDetail,
    this.model = '',
    this.modelEffort = '',
    this.provider = '',
    this.imageCount = 0,
    this.imageUrls = const [],
    this.fileNames = const [],
    this.agyResult,
    this.pmMode = false,
    this.hiddenPmContext = '',
    this.stepId = '',
    this.clientMessageId = '',
  });

  final int stepIndex;
  final String source;
  final String type;
  final String status;
  final DateTime createdAt;
  final String content;
  final String thinking;
  final List<ToolCallInfo> toolCalls;
  final AgyToolResult? agyResult;
  final int inputTokens;
  final int outputTokens;
  final int cacheReadTokens;
  final String agentName;
  final AgentWorkflowPhase phase;
  final String vietnameseTitle;
  final String vietnameseDetail;

  /// Model thực tế đã trả lời (vd. `claude-haiku-5-5`), rỗng nếu không xác định
  final String model;
  final String modelEffort;

  /// Provider đã trả lời (`claude-cli`, `agy`, `codex`, `codex-cli`, `opencode`), rỗng nếu không rõ
  final String provider;

  /// Số ảnh đính kèm trong tin người dùng hoặc kết quả công cụ
  final int imageCount;

  /// Đường dẫn tương đối tới từng ảnh đính kèm (vd. `/api/chat/attachment?...`)
  final List<String> imageUrls;

  /// Tên các tệp không phải ảnh đính kèm trong bước người dùng
  final List<String> fileNames;

  /// `true` nếu tin nhắn người dùng này gửi ở chế độ Project Manager (PM Mode)
  final bool pmMode;

  /// Khối ngữ cảnh PM đã ẩn kèm theo tin nhắn người dùng (vd. `<muop-pm-context ...>...</muop-pm-context>`)
  final String hiddenPmContext;

  /// Định danh ổn định do server cấp cho bước (giữ nguyên khi nội dung/trạng thái đổi); rỗng với dữ liệu cũ
  final String stepId;

  /// Mã định danh phía client gửi kèm tin nhắn người dùng (dùng khớp và gỡ widget tạm)
  final String clientMessageId;

  AgentStep copyWith({
    int? stepIndex,
    String? source,
    String? type,
    String? status,
    DateTime? createdAt,
    String? content,
    String? thinking,
    List<ToolCallInfo>? toolCalls,
    AgyToolResult? agyResult,
    int? inputTokens,
    int? outputTokens,
    int? cacheReadTokens,
    String? agentName,
    AgentWorkflowPhase? phase,
    String? vietnameseTitle,
    String? vietnameseDetail,
    String? model,
    String? modelEffort,
    String? provider,
    int? imageCount,
    List<String>? imageUrls,
    List<String>? fileNames,
    bool? pmMode,
    String? hiddenPmContext,
    String? stepId,
    String? clientMessageId,
  }) {
    return AgentStep(
      stepIndex: stepIndex ?? this.stepIndex,
      source: source ?? this.source,
      type: type ?? this.type,
      status: status ?? this.status,
      createdAt: createdAt ?? this.createdAt,
      content: content ?? this.content,
      thinking: thinking ?? this.thinking,
      toolCalls: toolCalls ?? this.toolCalls,
      agyResult: agyResult ?? this.agyResult,
      inputTokens: inputTokens ?? this.inputTokens,
      outputTokens: outputTokens ?? this.outputTokens,
      cacheReadTokens: cacheReadTokens ?? this.cacheReadTokens,
      agentName: agentName ?? this.agentName,
      phase: phase ?? this.phase,
      vietnameseTitle: vietnameseTitle ?? this.vietnameseTitle,
      vietnameseDetail: vietnameseDetail ?? this.vietnameseDetail,
      model: model ?? this.model,
      modelEffort: modelEffort ?? this.modelEffort,
      provider: provider ?? this.provider,
      imageCount: imageCount ?? this.imageCount,
      imageUrls: imageUrls ?? this.imageUrls,
      fileNames: fileNames ?? this.fileNames,
      pmMode: pmMode ?? this.pmMode,
      hiddenPmContext: hiddenPmContext ?? this.hiddenPmContext,
      stepId: stepId ?? this.stepId,
      clientMessageId: clientMessageId ?? this.clientMessageId,
    );
  }

  Map<String, dynamic> toJson() => {
    'stepIndex': stepIndex,
    'source': source,
    'type': type,
    'status': status,
    'createdAt': createdAt.toIso8601String(),
    'content': content,
    'thinking': thinking,
    if (agyResult != null) 'agyResult': agyResult!.toJson(),
    'toolCalls': toolCalls.map((e) => e.toJson()).toList(),
    'inputTokens': inputTokens,
    'outputTokens': outputTokens,
    'cacheReadTokens': cacheReadTokens,
    'agentName': agentName,
    'phase': phase.name,
    'vietnameseTitle': vietnameseTitle,
    'vietnameseDetail': vietnameseDetail,
    'model': model,
    if (modelEffort.isNotEmpty) 'modelEffort': modelEffort,
    if (provider.isNotEmpty) 'provider': provider,
    'imageCount': imageCount,
    'imageUrls': imageUrls,
    'fileNames': fileNames,
    if (pmMode) 'pmMode': pmMode,
    if (hiddenPmContext.isNotEmpty) 'hiddenPmContext': hiddenPmContext,
    if (stepId.isNotEmpty) 'stepId': stepId,
    if (clientMessageId.isNotEmpty) 'clientMessageId': clientMessageId,
  };

  factory AgentStep.fromJson(Map<String, dynamic> json) {
    final rawTools = json['toolCalls'];
    final tools = <ToolCallInfo>[];
    if (rawTools is List) {
      for (final item in rawTools) {
        if (item is Map<String, dynamic>) {
          tools.add(ToolCallInfo.fromJson(item));
        } else if (item is Map) {
          tools.add(ToolCallInfo.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    final type = '${json['type'] ?? 'GENERIC'}';
    final content = '${json['content'] ?? ''}';
    final pmMode = json['pmMode'] == true;
    final hiddenPmContext = (json['hiddenPmContext'] as String?) ?? '';
    return AgentStep(
      stepIndex: (json['stepIndex'] as num?)?.toInt() ?? 0,
      source: '${json['source'] ?? 'MODEL'}',
      type: type,
      status: '${json['status'] ?? 'DONE'}',
      createdAt:
          DateTime.tryParse('${json['createdAt'] ?? ''}') ?? DateTime.now(),
      content: type == 'USER_INPUT' && (pmMode || hiddenPmContext.isNotEmpty)
          ? _cleanPmHandoff(content)
          : content,
      thinking: '${json['thinking'] ?? ''}',
      toolCalls: tools,
      agyResult: json['agyResult'] is Map
          ? AgyToolResult.fromJson(
              Map<String, dynamic>.from(json['agyResult'] as Map),
            )
          : null,
      inputTokens: (json['inputTokens'] as num?)?.toInt() ?? 0,
      outputTokens: (json['outputTokens'] as num?)?.toInt() ?? 0,
      cacheReadTokens: (json['cacheReadTokens'] as num?)?.toInt() ?? 0,
      agentName: '${json['agentName'] ?? 'Coordinator'}',
      phase: AgentWorkflowPhase.fromName(json['phase'] as String?),
      vietnameseTitle: '${json['vietnameseTitle'] ?? ''}',
      vietnameseDetail: '${json['vietnameseDetail'] ?? ''}',
      model: '${json['model'] ?? ''}',
      modelEffort: '${json['modelEffort'] ?? ''}',
      provider: '${json['provider'] ?? ''}',
      imageCount: (json['imageCount'] as num?)?.toInt() ?? 0,
      imageUrls:
          (json['imageUrls'] as List?)?.map((e) => '$e').toList() ?? const [],
      fileNames:
          (json['fileNames'] as List?)
              ?.map((e) => '$e'.trim())
              .where((e) => e.isNotEmpty)
              .toList() ??
          const [],
      pmMode: pmMode,
      hiddenPmContext: hiddenPmContext,
      stepId: '${json['stepId'] ?? ''}',
      clientMessageId: '${json['clientMessageId'] ?? ''}',
    );
  }
}

class SubagentLane {
  const SubagentLane({
    required this.id,
    required this.name,
    required this.role,
    required this.targetRepo,
    required this.status,
    required this.currentPhase,
    required this.currentStepIndex,
    required this.currentActionText,
    required this.currentToolName,
    required this.promptBrief,
    required this.steps,
    required this.progress,
    required this.filesModified,
    this.lastUpdated,
    this.parentId = '',
    this.spawned = false,
    this.spawnStepIndex = 0,
    this.spawnedAt,
    this.memberSource = '',
    this.isDelegated = false,
    this.taskId = '',
    this.childConversationId = '',
    this.assignedModel = '',
    this.depth = 0,
    this.fallbackAttempts = 0,
    this.summary = '',
    this.error = '',
    this.fallbackHistory = const [],
    this.totalInputTokens = 0,
    this.totalOutputTokens = 0,
    this.totalCacheTokens = 0,
    this.contextTokens = 0,
    this.totalSteps = 0,
    this.reasoningEffort = '',
    this.startedAt,
    this.filesAddedLines = 0,
    this.filesRemovedLines = 0,
  });

  final String id;
  final String name;
  final String role;
  final String targetRepo;
  final AgentStatus status;
  final AgentWorkflowPhase currentPhase;
  final int currentStepIndex;
  final String currentActionText;
  final String currentToolName;
  final String promptBrief;
  final List<AgentStep> steps;
  final double progress;
  final List<String> filesModified;
  final DateTime? lastUpdated;

  /// Id của lane cha (sub-agent đã spawn ra lane này); rỗng nếu là con trực tiếp của conversation
  final String parentId;

  /// `true` nếu là subagent thật được gọi (hoặc coordinator); `false` nếu chỉ suy đoán từ tên agent
  final bool spawned;

  /// Bước của lần gọi subagent trong transcript cha. Lane thuộc lượt nào: bước của lượt đó
  /// chứa `spawnStepIndex` (xem `lanesForTurn`). Lane không phải lần gọi = 0.
  final int spawnStepIndex;

  /// Thời điểm bước gọi subagent. Chung cho mọi thành viên của một chuỗi nên dùng để gắn lane vào lượt
  /// (`null` với dữ liệu cũ: dùng [spawnStepIndex]).
  final DateTime? spawnedAt;

  /// Nguồn (`claude-cli` | `agy` | `codex` | `opencode`) của thành viên chuỗi sinh ra lane; rỗng khi không thuộc chuỗi
  final String memberSource;

  /// Sub-agent được giao việc qua API/MCP `/api/delegation/*` (không phải spawn native)
  final bool isDelegated;
  final String taskId;
  final String childConversationId;
  final String assignedModel;
  final int depth;
  final int fallbackAttempts;
  final String summary;
  final String error;
  final List<String> fallbackHistory;
  final int totalInputTokens;
  final int totalOutputTokens;
  final int totalCacheTokens;
  final int contextTokens;
  final int totalSteps;
  final String reasoningEffort;
  final DateTime? startedAt;
  final int filesAddedLines;
  final int filesRemovedLines;

  /// Tổng token thực thi: ưu tiên số tổng từ máy chủ (đúng cho cả Codex và subagent >25 bước),
  /// fallback cộng từ `steps` khi làm việc với snapshot/fixture cũ.
  int get totalTokens {
    final serverTotal = totalInputTokens + totalOutputTokens;
    if (serverTotal > 0) return serverTotal;
    return steps.fold<int>(0, (sum, s) => sum + s.inputTokens + s.outputTokens);
  }

  /// Thời điểm bắt đầu tốt nhất: ưu tiên `startedAt`, sau đó `spawnedAt`, cuối cùng bước đầu tiên.
  DateTime? get effectiveStartedAt =>
      startedAt ??
      spawnedAt ??
      (steps.isNotEmpty ? steps.first.createdAt : null);

  /// Lane cũ của một session đã dừng: lane còn đang chạy/chờ thì chuyển sang trạng thái kết thúc,
  /// để không hiển thị subagent "đang chạy" khi conversation đã hoàn tất hoặc bị gián đoạn.
  SubagentLane settledFor(AgentStatus sessionStatus) {
    if (status != AgentStatus.running && status != AgentStatus.waiting) {
      return this;
    }
    final next = sessionStatus == AgentStatus.interrupted
        ? AgentStatus.interrupted
        : AgentStatus.completed;
    return SubagentLane(
      id: id,
      name: name,
      role: role,
      targetRepo: targetRepo,
      status: next,
      currentPhase: currentPhase,
      currentStepIndex: currentStepIndex,
      currentActionText: currentActionText,
      currentToolName: 'standby',
      promptBrief: promptBrief,
      steps: steps,
      progress: 1.0,
      filesModified: filesModified,
      lastUpdated: lastUpdated,
      parentId: parentId,
      spawned: spawned,
      spawnStepIndex: spawnStepIndex,
      spawnedAt: spawnedAt,
      memberSource: memberSource,
      isDelegated: isDelegated,
      taskId: taskId,
      childConversationId: childConversationId,
      assignedModel: assignedModel,
      depth: depth,
      fallbackAttempts: fallbackAttempts,
      summary: summary,
      error: error,
      fallbackHistory: fallbackHistory,
      totalInputTokens: totalInputTokens,
      totalOutputTokens: totalOutputTokens,
      totalCacheTokens: totalCacheTokens,
      contextTokens: contextTokens,
      totalSteps: totalSteps,
      reasoningEffort: reasoningEffort,
      startedAt: startedAt,
      filesAddedLines: filesAddedLines,
      filesRemovedLines: filesRemovedLines,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'role': role,
    'parentId': parentId,
    'spawned': spawned,
    'spawnStepIndex': spawnStepIndex,
    'spawnedAt': spawnedAt?.toIso8601String() ?? '',
    'memberSource': memberSource,
    if (isDelegated) 'isDelegated': isDelegated,
    if (taskId.isNotEmpty) 'taskId': taskId,
    if (childConversationId.isNotEmpty)
      'childConversationId': childConversationId,
    if (assignedModel.isNotEmpty) 'assignedModel': assignedModel,
    if (depth > 0) 'depth': depth,
    if (fallbackAttempts > 0) 'fallbackAttempts': fallbackAttempts,
    if (summary.isNotEmpty) 'summary': summary,
    if (error.isNotEmpty) 'error': error,
    if (fallbackHistory.isNotEmpty) 'fallbackHistory': fallbackHistory,
    if (totalInputTokens > 0) 'totalInputTokens': totalInputTokens,
    if (totalOutputTokens > 0) 'totalOutputTokens': totalOutputTokens,
    if (totalCacheTokens > 0) 'totalCacheTokens': totalCacheTokens,
    if (contextTokens > 0) 'contextTokens': contextTokens,
    if (totalSteps > 0) 'totalSteps': totalSteps,
    if (reasoningEffort.isNotEmpty) 'reasoningEffort': reasoningEffort,
    if (startedAt != null) 'startedAt': startedAt!.toIso8601String(),
    if (filesAddedLines > 0) 'filesAddedLines': filesAddedLines,
    if (filesRemovedLines > 0) 'filesRemovedLines': filesRemovedLines,
    'targetRepo': targetRepo,
    'status': status.name,
    'currentPhase': currentPhase.name,
    'currentStepIndex': currentStepIndex,
    'currentActionText': currentActionText,
    'currentToolName': currentToolName,
    'promptBrief': promptBrief,
    'steps': steps.map((e) => e.toJson()).toList(),
    'progress': progress,
    'filesModified': filesModified,
    'lastUpdated': lastUpdated?.toIso8601String(),
  };

  factory SubagentLane.fromJson(Map<String, dynamic> json) {
    final rawSteps = json['steps'];
    final parsedSteps = <AgentStep>[];
    if (rawSteps is List) {
      for (final item in rawSteps) {
        if (item is Map) {
          parsedSteps.add(AgentStep.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    final rawFiles = json['filesModified'];
    final parsedFiles = <String>[];
    if (rawFiles is List) {
      for (final f in rawFiles) {
        parsedFiles.add('$f');
      }
    }
    return SubagentLane(
      id: '${json['id'] ?? ''}',
      name: '${json['name'] ?? ''}',
      role: '${json['role'] ?? ''}',
      targetRepo: '${json['targetRepo'] ?? ''}',
      status: AgentStatus.fromName(json['status'] as String?),
      currentPhase: AgentWorkflowPhase.fromName(
        json['currentPhase'] as String?,
      ),
      currentStepIndex: (json['currentStepIndex'] as num?)?.toInt() ?? 0,
      currentActionText: '${json['currentActionText'] ?? ''}',
      currentToolName: '${json['currentToolName'] ?? 'standby'}',
      promptBrief: '${json['promptBrief'] ?? ''}',
      steps: parsedSteps,
      progress: (json['progress'] as num?)?.toDouble() ?? 0.0,
      filesModified: parsedFiles,
      lastUpdated: json['lastUpdated'] != null
          ? DateTime.tryParse('${json['lastUpdated']}')
          : null,
      parentId: '${json['parentId'] ?? ''}',
      spawned: json['spawned'] == true,
      spawnStepIndex: (json['spawnStepIndex'] as num?)?.toInt() ?? 0,
      spawnedAt: DateTime.tryParse('${json['spawnedAt'] ?? ''}'),
      memberSource: '${json['memberSource'] ?? ''}',
      isDelegated: json['isDelegated'] == true,
      taskId: '${json['taskId'] ?? ''}',
      childConversationId: '${json['childConversationId'] ?? ''}',
      assignedModel: '${json['assignedModel'] ?? ''}',
      depth: (json['depth'] as num?)?.toInt() ?? 0,
      fallbackAttempts: (json['fallbackAttempts'] as num?)?.toInt() ?? 0,
      summary: '${json['summary'] ?? ''}',
      error: '${json['error'] ?? ''}',
      fallbackHistory:
          (json['fallbackHistory'] as List?)?.map((e) => '$e').toList() ??
          const [],
      totalInputTokens: (json['totalInputTokens'] as num?)?.toInt() ?? 0,
      totalOutputTokens: (json['totalOutputTokens'] as num?)?.toInt() ?? 0,
      totalCacheTokens: (json['totalCacheTokens'] as num?)?.toInt() ?? 0,
      contextTokens: (json['contextTokens'] as num?)?.toInt() ?? 0,
      totalSteps: (json['totalSteps'] as num?)?.toInt() ?? 0,
      reasoningEffort: '${json['reasoningEffort'] ?? ''}',
      startedAt: DateTime.tryParse('${json['startedAt'] ?? ''}'),
      filesAddedLines: (json['filesAddedLines'] as num?)?.toInt() ?? 0,
      filesRemovedLines: (json['filesRemovedLines'] as num?)?.toInt() ?? 0,
    );
  }
}

class FileTouchRecord {
  const FileTouchRecord({
    required this.path,
    required this.action,
    required this.repo,
    required this.agentName,
    required this.stepIndex,
    required this.timestamp,
    this.addedLines = 0,
    this.removedLines = 0,
    this.diffPreview = '',
    this.source = '',
  });

  final String path;
  final String action;
  final String repo;
  final String agentName;
  final int stepIndex;
  final DateTime timestamp;
  final int addedLines;
  final int removedLines;
  final String diffPreview;

  /// `bash` khi thay đổi được suy ra từ lệnh Bash, rỗng khi từ tool Edit/Write
  final String source;

  String get basename {
    final parts = path.split('/');
    return parts.isNotEmpty ? parts.last : path;
  }

  bool get isModifiedOrCreated =>
      action == 'EDIT' ||
      action == 'WRITE' ||
      addedLines > 0 ||
      removedLines > 0;

  Map<String, dynamic> toJson() => {
    'path': path,
    'action': action,
    'repo': repo,
    'agentName': agentName,
    'stepIndex': stepIndex,
    'timestamp': timestamp.toIso8601String(),
    'addedLines': addedLines,
    'removedLines': removedLines,
    'diffPreview': diffPreview,
    'source': source,
  };

  factory FileTouchRecord.fromJson(Map<String, dynamic> json) {
    return FileTouchRecord(
      path: '${json['path'] ?? ''}',
      action: '${json['action'] ?? 'READ'}',
      repo: '${json['repo'] ?? 'system'}',
      agentName: '${json['agentName'] ?? 'Coordinator'}',
      stepIndex: (json['stepIndex'] as num?)?.toInt() ?? 0,
      timestamp:
          DateTime.tryParse('${json['timestamp'] ?? ''}') ?? DateTime.now(),
      addedLines: (json['addedLines'] as num?)?.toInt() ?? 0,
      removedLines: (json['removedLines'] as num?)?.toInt() ?? 0,
      diffPreview: '${json['diffPreview'] ?? ''}',
      source: '${json['source'] ?? ''}',
    );
  }
}

class CommandExecutionRecord {
  const CommandExecutionRecord({
    required this.commandLine,
    required this.summary,
    required this.agentName,
    required this.stepIndex,
    required this.timestamp,
    required this.outputPreview,
    required this.isSuccess,
  });

  final String commandLine;
  final String summary;
  final String agentName;
  final int stepIndex;
  final DateTime timestamp;
  final String outputPreview;
  final bool isSuccess;

  Map<String, dynamic> toJson() => {
    'commandLine': commandLine,
    'summary': summary,
    'agentName': agentName,
    'stepIndex': stepIndex,
    'timestamp': timestamp.toIso8601String(),
    'outputPreview': outputPreview,
    'isSuccess': isSuccess,
  };

  factory CommandExecutionRecord.fromJson(Map<String, dynamic> json) {
    return CommandExecutionRecord(
      commandLine: '${json['commandLine'] ?? ''}',
      summary: '${json['summary'] ?? ''}',
      agentName: '${json['agentName'] ?? 'Coordinator'}',
      stepIndex: (json['stepIndex'] as num?)?.toInt() ?? 0,
      timestamp:
          DateTime.tryParse('${json['timestamp'] ?? ''}') ?? DateTime.now(),
      outputPreview: '${json['outputPreview'] ?? ''}',
      isSuccess: json['isSuccess'] != false,
    );
  }
}

/// Tóm tắt một conversation thành viên trong cuộc hội thoại ghép (bàn giao giữa các provider),
/// dùng để vẽ các nút gốc song song trên sơ đồ Agent map cùng cây sub-agent của nó.
class MergedMemberSummary {
  const MergedMemberSummary({
    required this.id,
    this.label = '',
    this.source = 'agy',
    this.status = AgentStatus.completed,
    this.contextModel = '',
    this.contextTokens = 0,
    this.selectedModel = '',
    this.steps = const [],
    this.filesTouched = const [],
  });

  final String id;
  final String label;
  final String source;
  final AgentStatus status;
  final String contextModel;
  final int contextTokens;
  final String selectedModel;
  final List<AgentStep> steps;
  final List<String> filesTouched;

  MergedMemberSummary copyWith({
    String? id,
    String? label,
    String? source,
    AgentStatus? status,
    String? contextModel,
    int? contextTokens,
    String? selectedModel,
    List<AgentStep>? steps,
    List<String>? filesTouched,
  }) {
    return MergedMemberSummary(
      id: id ?? this.id,
      label: label ?? this.label,
      source: source ?? this.source,
      status: status ?? this.status,
      contextModel: contextModel ?? this.contextModel,
      contextTokens: contextTokens ?? this.contextTokens,
      selectedModel: selectedModel ?? this.selectedModel,
      steps: steps ?? this.steps,
      filesTouched: filesTouched ?? this.filesTouched,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'label': label,
    'source': source,
    'status': status.name,
    'contextModel': contextModel,
    'contextTokens': contextTokens,
    'selectedModel': selectedModel,
    'steps': steps.map((e) => e.toJson()).toList(),
    'filesTouched': filesTouched,
  };

  factory MergedMemberSummary.fromJson(Map<String, dynamic> json) {
    final steps = <AgentStep>[];
    if (json['steps'] is List) {
      for (final item in json['steps'] as List) {
        if (item is Map) {
          steps.add(AgentStep.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return MergedMemberSummary(
      id: '${json['id'] ?? ''}',
      label: '${json['label'] ?? ''}',
      source: '${json['source'] ?? 'agy'}',
      status: AgentStatus.fromName(json['status'] as String?),
      contextModel: '${json['contextModel'] ?? ''}',
      contextTokens: (json['contextTokens'] as num?)?.toInt() ?? 0,
      selectedModel: '${json['selectedModel'] ?? ''}',
      steps: steps,
      filesTouched:
          (json['filesTouched'] as List?)?.map((e) => '$e').toList() ??
          const [],
    );
  }
}

class ConversationSession {
  const ConversationSession({
    required this.id,
    required this.title,
    required this.createdAt,
    required this.updatedAt,
    required this.status,
    required this.currentPhase,
    required this.steps,
    required this.subagentLanes,
    required this.filesTouched,
    required this.commandsRun,
    required this.totalInputTokens,
    required this.totalOutputTokens,
    required this.totalCacheTokens,
    this.projectName = '',
    this.projectPath = '',
    this.isSimulated = false,
    this.pendingPlans = const [],
    this.gitSyncStatus,
    this.isInterrupted = false,
    this.interruptedReason,
    this.customAgents = const [],
    this.availableAgents = const ['Coordinator'],
    this.hasParallelFlow = false,
    this.source = 'agy',
    this.contextTokens = 0,
    this.contextModel = '',
    this.selectedModel = '',
    this.lanesLoaded = false,
    this.pinned = false,
    this.mergedMembers = const [],
  });

  final String id;
  final String title;
  final DateTime createdAt;
  final DateTime updatedAt;
  final AgentStatus status;
  final AgentWorkflowPhase currentPhase;
  final List<AgentStep> steps;
  final List<SubagentLane> subagentLanes;

  /// Server đã dựng đầy đủ lane cho lượt này (kể cả khi rỗng). `false` nghĩa là snapshot gọn,
  /// lane chưa biết, client giữ lane đã nạp trước đó.
  final bool lanesLoaded;
  final List<FileTouchRecord> filesTouched;
  final List<CommandExecutionRecord> commandsRun;
  final int totalInputTokens;
  final int totalOutputTokens;
  final int totalCacheTokens;
  final String projectName;
  final String projectPath;
  final bool isSimulated;
  final List<PlanArtifactInfo> pendingPlans;
  final GitSyncStatus? gitSyncStatus;
  final bool isInterrupted;
  final String? interruptedReason;
  final List<CustomAgentSpec> customAgents;
  final List<String> availableAgents;
  final bool hasParallelFlow;
  final String source;

  /// Số token context đang dùng ở lượt gọi model gần nhất (0 = chưa rõ)
  final int contextTokens;

  /// Model id (có tiền tố provider) của lượt gần nhất, dùng để tra giới hạn context
  final String contextModel;

  /// Model kèm mức đã chọn cho conversation (vd. `claude-cli:claude-haiku-5-5-high`, `codex:gpt-6-sol-high`, `opencode:opencode/deepseek-v4.1-flash-free#low`), rỗng nếu chưa ghi nhận
  final String selectedModel;

  /// Conversation được ghim trong project. Trạng thái nằm trên máy chủ, mọi client thấy cùng một giá trị.
  final bool pinned;

  /// Các conversation thành viên khi đây là conversation ghép (chuỗi conversation `thread`).
  /// Có từ 2 phần tử trở lên thì Agent map vẽ song song mỗi thành viên một nút gốc.
  final List<MergedMemberSummary> mergedMembers;

  int get subagentCount => subagentLanes.length;

  ConversationSession copyWith({
    String? id,
    String? title,
    DateTime? createdAt,
    DateTime? updatedAt,
    AgentStatus? status,
    AgentWorkflowPhase? currentPhase,
    List<AgentStep>? steps,
    List<SubagentLane>? subagentLanes,
    bool? lanesLoaded,
    List<FileTouchRecord>? filesTouched,
    List<CommandExecutionRecord>? commandsRun,
    int? totalInputTokens,
    int? totalOutputTokens,
    int? totalCacheTokens,
    String? projectName,
    String? projectPath,
    bool? isSimulated,
    List<PlanArtifactInfo>? pendingPlans,
    GitSyncStatus? gitSyncStatus,
    bool? isInterrupted,
    String? interruptedReason,
    List<CustomAgentSpec>? customAgents,
    List<String>? availableAgents,
    bool? hasParallelFlow,
    String? source,
    int? contextTokens,
    String? contextModel,
    String? selectedModel,
    bool? pinned,
    List<MergedMemberSummary>? mergedMembers,
  }) {
    return ConversationSession(
      id: id ?? this.id,
      title: title ?? this.title,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      status: status ?? this.status,
      currentPhase: currentPhase ?? this.currentPhase,
      steps: steps ?? this.steps,
      subagentLanes: subagentLanes ?? this.subagentLanes,
      lanesLoaded: lanesLoaded ?? this.lanesLoaded,
      filesTouched: filesTouched ?? this.filesTouched,
      commandsRun: commandsRun ?? this.commandsRun,
      totalInputTokens: totalInputTokens ?? this.totalInputTokens,
      totalOutputTokens: totalOutputTokens ?? this.totalOutputTokens,
      totalCacheTokens: totalCacheTokens ?? this.totalCacheTokens,
      projectName: projectName ?? this.projectName,
      projectPath: projectPath ?? this.projectPath,
      isSimulated: isSimulated ?? this.isSimulated,
      pendingPlans: pendingPlans ?? this.pendingPlans,
      gitSyncStatus: gitSyncStatus ?? this.gitSyncStatus,
      isInterrupted: isInterrupted ?? this.isInterrupted,
      interruptedReason: interruptedReason ?? this.interruptedReason,
      customAgents: customAgents ?? this.customAgents,
      availableAgents: availableAgents ?? this.availableAgents,
      hasParallelFlow: hasParallelFlow ?? this.hasParallelFlow,
      source: source ?? this.source,
      contextTokens: contextTokens ?? this.contextTokens,
      contextModel: contextModel ?? this.contextModel,
      selectedModel: selectedModel ?? this.selectedModel,
      pinned: pinned ?? this.pinned,
      mergedMembers: mergedMembers ?? this.mergedMembers,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'createdAt': createdAt.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
    'status': status.name,
    'currentPhase': currentPhase.name,
    'steps': steps.map((e) => e.toJson()).toList(),
    'subagentLanes': subagentLanes.map((e) => e.toJson()).toList(),
    'lanesLoaded': lanesLoaded,
    'filesTouched': filesTouched.map((e) => e.toJson()).toList(),
    'commandsRun': commandsRun.map((e) => e.toJson()).toList(),
    'totalInputTokens': totalInputTokens,
    'totalOutputTokens': totalOutputTokens,
    'totalCacheTokens': totalCacheTokens,
    'projectName': projectName,
    'projectPath': projectPath,
    'isSimulated': isSimulated,
    'pendingPlans': pendingPlans.map((e) => e.toJson()).toList(),
    'gitSyncStatus': gitSyncStatus?.toJson(),
    'isInterrupted': isInterrupted,
    'interruptedReason': interruptedReason,
    'customAgents': customAgents.map((e) => e.toJson()).toList(),
    'availableAgents': availableAgents,
    'hasParallelFlow': hasParallelFlow,
    'source': source,
    'contextTokens': contextTokens,
    'contextModel': contextModel,
    'selectedModel': selectedModel,
    'pinned': pinned,
    if (mergedMembers.isNotEmpty)
      'mergedMembers': mergedMembers.map((e) => e.toJson()).toList(),
  };

  factory ConversationSession.fromJson(Map<String, dynamic> json) {
    final steps = <AgentStep>[];
    if (json['steps'] is List) {
      for (final item in json['steps'] as List) {
        if (item is Map) {
          steps.add(AgentStep.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }

    final lanes = <SubagentLane>[];
    if (json['subagentLanes'] is List) {
      for (final item in json['subagentLanes'] as List) {
        if (item is Map) {
          lanes.add(SubagentLane.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }

    final files = <FileTouchRecord>[];
    if (json['filesTouched'] is List) {
      for (final item in json['filesTouched'] as List) {
        if (item is Map) {
          files.add(FileTouchRecord.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }

    final commands = <CommandExecutionRecord>[];
    if (json['commandsRun'] is List) {
      for (final item in json['commandsRun'] as List) {
        if (item is Map) {
          commands.add(
            CommandExecutionRecord.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }

    final customList = <CustomAgentSpec>[];
    if (json['customAgents'] is List) {
      for (final item in json['customAgents'] as List) {
        if (item is Map) {
          customList.add(
            CustomAgentSpec.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    final availList = <String>[];
    if (json['availableAgents'] is List) {
      for (final a in json['availableAgents'] as List) {
        availList.add('$a');
      }
    }

    return ConversationSession(
      id: '${json['id'] ?? ''}',
      title: '${json['title'] ?? ''}',
      createdAt:
          DateTime.tryParse('${json['createdAt'] ?? ''}') ?? DateTime.now(),
      updatedAt:
          DateTime.tryParse('${json['updatedAt'] ?? ''}') ?? DateTime.now(),
      status: AgentStatus.fromName(json['status'] as String?),
      currentPhase: AgentWorkflowPhase.fromName(
        json['currentPhase'] as String?,
      ),
      steps: steps,
      subagentLanes: lanes,
      lanesLoaded: json['lanesLoaded'] == true,
      filesTouched: files,
      commandsRun: commands,
      totalInputTokens: (json['totalInputTokens'] as num?)?.toInt() ?? 0,
      totalOutputTokens: (json['totalOutputTokens'] as num?)?.toInt() ?? 0,
      totalCacheTokens: (json['totalCacheTokens'] as num?)?.toInt() ?? 0,
      projectName: '${json['projectName'] ?? ''}',
      projectPath: '${json['projectPath'] ?? ''}',
      isSimulated: json['isSimulated'] == true,
      pendingPlans: (json['pendingPlans'] is List)
          ? (json['pendingPlans'] as List)
                .whereType<Map>()
                .map(
                  (e) =>
                      PlanArtifactInfo.fromJson(Map<String, dynamic>.from(e)),
                )
                .toList()
          : const [],
      gitSyncStatus: json['gitSyncStatus'] is Map
          ? GitSyncStatus.fromJson(
              Map<String, dynamic>.from(json['gitSyncStatus'] as Map),
            )
          : null,
      isInterrupted: json['isInterrupted'] == true,
      interruptedReason: json['interruptedReason']?.toString(),
      customAgents: customList,
      availableAgents: availList.isNotEmpty ? availList : const ['Coordinator'],
      hasParallelFlow: json['hasParallelFlow'] == true,
      source: '${json['source'] ?? 'agy'}',
      contextTokens: (json['contextTokens'] as num?)?.toInt() ?? 0,
      contextModel: '${json['contextModel'] ?? ''}',
      selectedModel: '${json['selectedModel'] ?? ''}',
      pinned: json['pinned'] == true,
      mergedMembers: (json['mergedMembers'] is List)
          ? (json['mergedMembers'] as List)
                .whereType<Map>()
                .map(
                  (e) => MergedMemberSummary.fromJson(
                    Map<String, dynamic>.from(e),
                  ),
                )
                .toList()
          : const [],
    );
  }
}

class ModelQuotaBucket {
  const ModelQuotaBucket({
    required this.bucketId,
    required this.displayName,
    required this.description,
    required this.window,
    required this.remainingFraction,
    required this.remainingPercent,
    required this.resetTime,
  });

  final String bucketId;
  final String displayName;
  final String description;
  final String window; // 'weekly' or '5h'
  final double remainingFraction;
  final double remainingPercent;
  final String resetTime;

  Map<String, dynamic> toJson() => {
    'bucketId': bucketId,
    'displayName': displayName,
    'description': description,
    'window': window,
    'remainingFraction': remainingFraction,
    'remainingPercent': remainingPercent,
    'resetTime': resetTime,
  };

  factory ModelQuotaBucket.fromJson(Map<String, dynamic> json) {
    final frac =
        (json['remainingFraction'] as num?)?.toDouble().clamp(0.0, 1.0) ?? 1.0;
    final pct =
        (json['remainingPercent'] as num?)?.toDouble() ??
        (frac * 100.0).roundToDouble();
    return ModelQuotaBucket(
      bucketId: '${json['bucketId'] ?? ''}',
      displayName: '${json['displayName'] ?? ''}',
      description: '${json['description'] ?? ''}',
      window: '${json['window'] ?? 'weekly'}',
      remainingFraction: frac,
      remainingPercent: pct,
      resetTime: '${json['resetTime'] ?? ''}',
    );
  }
}

class ModelQuotaGroup {
  const ModelQuotaGroup({
    required this.displayName,
    required this.description,
    required this.buckets,
  });

  final String displayName;
  final String description;
  final List<ModelQuotaBucket> buckets;

  ModelQuotaBucket? get weeklyBucket {
    for (final b in buckets) {
      if (b.window == 'weekly' ||
          b.bucketId.contains('weekly') ||
          b.bucketId.contains('seven_day')) {
        return b;
      }
    }
    return null;
  }

  ModelQuotaBucket? get fiveHourBucket {
    for (final b in buckets) {
      if (b.window == '5h' ||
          b.bucketId.contains('5h') ||
          b.bucketId.contains('five_hour')) {
        return b;
      }
    }
    return null;
  }

  Map<String, dynamic> toJson() => {
    'displayName': displayName,
    'description': description,
    'buckets': buckets.map((e) => e.toJson()).toList(),
  };

  factory ModelQuotaGroup.fromJson(Map<String, dynamic> json) {
    final list = <ModelQuotaBucket>[];
    if (json['buckets'] is List) {
      for (final item in json['buckets'] as List) {
        if (item is Map) {
          list.add(ModelQuotaBucket.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return ModelQuotaGroup(
      displayName: '${json['displayName'] ?? ''}',
      description: '${json['description'] ?? ''}',
      buckets: list,
    );
  }
}

/// Metadata chung của server (`meta:update`, `GET /api/meta`): project, model, máy chủ
/// Model agy của một tài khoản sandbox đang đăng nhập (lấy qua hub của tài khoản đó). `modelIds` là id
/// đầy đủ (`agy:<model>`), cùng id với tài khoản chính nhưng chạy bằng tài khoản này.
class AgySandboxModelSet {
  const AgySandboxModelSet({
    required this.accountId,
    required this.label,
    required this.modelIds,
  });

  final String accountId;
  final String label;
  final List<String> modelIds;
}

/// Bóc danh sách model theo tài khoản sandbox (`agySandboxModels`, `claudeSandboxModels`,
/// `codexSandboxModels`). Thiếu trường hoặc sai kiểu thì trả danh sách rỗng.
List<AgySandboxModelSet> parseSandboxModelSets(Object? raw) {
  if (raw is! List) return const [];
  final sets = <AgySandboxModelSet>[];
  for (final item in raw) {
    if (item is! Map) continue;
    sets.add(
      AgySandboxModelSet(
        accountId: '${item['accountId'] ?? ''}',
        label: '${item['label'] ?? ''}',
        modelIds: [
          if (item['modelIds'] is List)
            for (final m in item['modelIds'] as List) '$m',
        ],
      ),
    );
  }
  return sets;
}

class ServerMeta {
  const ServerMeta({
    required this.projects,
    required this.availableModels,
    required this.modelLabels,
    required this.modelContextLimits,
    required this.hostname,
    required this.lanIps,
    required this.port,
    this.effortLevels = const [],
    this.workspaceRoot = '',
    this.homeDir = '',
    this.agySandboxModels = const [],
    this.claudeSandboxModels = const [],
    this.codexSandboxModels = const [],
  });

  final List<ProjectWorkspace> projects;
  final List<String> availableModels;

  /// Model của từng tài khoản agy sandbox (rỗng nếu không có tài khoản nào đăng nhập)
  final List<AgySandboxModelSet> agySandboxModels;

  /// Model của từng tài khoản Claude Code sandbox đã đăng nhập (`claudeSandboxModels`, cùng dạng agy)
  final List<AgySandboxModelSet> claudeSandboxModels;

  /// Model của từng tài khoản Codex sandbox đã đăng nhập (`codexSandboxModels`, cùng dạng agy)
  final List<AgySandboxModelSet> codexSandboxModels;

  /// Nhãn hiển thị theo id model, lấy từ `agy models`
  final Map<String, String> modelLabels;

  /// Giới hạn context theo model id (ví dụ `agy:gemini-4-argon-medium` → 256000)
  final Map<String, int> modelContextLimits;
  final String hostname;
  final List<String> lanIps;
  final int port;

  /// Mức suy nghĩ (effort) mà CLI của server hỗ trợ, theo thứ tự từ thấp đến cao; rỗng nếu không rõ
  final List<String> effortLevels;

  /// Thư mục project đã chọn trong Khởi tạo (rỗng nếu chưa chọn): gốc mặc định, không đoán trên client
  final String workspaceRoot;

  /// Thư mục home của user đang chạy server
  final String homeDir;

  factory ServerMeta.fromJson(Map<String, dynamic> json) {
    final projects = <ProjectWorkspace>[];
    if (json['projects'] is List) {
      for (final item in json['projects'] as List) {
        if (item is Map) {
          projects.add(
            ProjectWorkspace.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    final models = <String>[];
    if (json['availableModels'] is List) {
      models.addAll((json['availableModels'] as List).map((e) => '$e'));
    }
    final labels = <String, String>{};
    if (json['modelLabels'] is Map) {
      (json['modelLabels'] as Map).forEach((k, v) => labels['$k'] = '$v');
    }
    final limits = <String, int>{};
    if (json['modelContextLimits'] is Map) {
      (json['modelContextLimits'] as Map).forEach((k, v) {
        if (v is num) limits['$k'] = v.toInt();
      });
    }
    final ips = <String>[];
    if (json['lanIps'] is List) {
      ips.addAll((json['lanIps'] as List).map((e) => '$e'));
    }
    final sandboxSets = parseSandboxModelSets(json['agySandboxModels']);
    final claudeSets = parseSandboxModelSets(json['claudeSandboxModels']);
    final codexSets = parseSandboxModelSets(json['codexSandboxModels']);
    return ServerMeta(
      projects: projects,
      availableModels: models,
      modelLabels: labels,
      modelContextLimits: limits,
      hostname: '${json['hostname'] ?? ''}',
      lanIps: ips,
      port: (json['port'] as num?)?.toInt() ?? 0,
      effortLevels: [
        if (json['effortLevels'] is List)
          for (final e in json['effortLevels'] as List) '$e',
      ],
      workspaceRoot: '${json['workspaceRoot'] ?? ''}',
      homeDir: '${json['homeDir'] ?? ''}',
      agySandboxModels: sandboxSets,
      claudeSandboxModels: claudeSets,
      codexSandboxModels: codexSets,
    );
  }
}

class SessionStepsPageResult {
  const SessionStepsPageResult({
    required this.sessionId,
    required this.steps,
    required this.hasMore,
    required this.earliestStepIndex,
    required this.totalSteps,
  });

  final String sessionId;
  final List<AgentStep> steps;
  final bool hasMore;
  final int earliestStepIndex;
  final int totalSteps;

  factory SessionStepsPageResult.fromJson(Map<String, dynamic> json) {
    final rawSteps = json['steps'] as List? ?? const [];
    return SessionStepsPageResult(
      sessionId: json['sessionId']?.toString() ?? '',
      steps: rawSteps
          .whereType<Map<String, dynamic>>()
          .map(AgentStep.fromJson)
          .toList(),
      hasMore: json['hasMore'] == true,
      earliestStepIndex: (json['earliestStepIndex'] as num?)?.toInt() ?? 0,
      totalSteps: (json['totalSteps'] as num?)?.toInt() ?? 0,
    );
  }
}

/// Đưa conversation đã ghim lên đầu, giữ nguyên thứ tự cũ trong mỗi nhóm (đã ghim / chưa ghim)
List<ConversationSession> pinnedFirst(List<ConversationSession> sessions) => [
  ...sessions.where((s) => s.pinned),
  ...sessions.where((s) => !s.pinned),
];

/// Tóm tắt một conversation dành riêng cho sidebar (`sessions:list`, `session:summary`).
/// Tách biệt với kho chi tiết [ConversationSession] để dữ liệu tóm tắt không ghi đè steps/lanes.
class SessionSummary {
  const SessionSummary({
    required this.id,
    required this.title,
    required this.createdAt,
    required this.updatedAt,
    required this.status,
    required this.currentPhase,
    this.projectName = '',
    this.projectPath = '',
    this.source = 'agy',
    this.contextTokens = 0,
    this.contextModel = '',
    this.selectedModel = '',
    this.pinned = false,
    this.isRunning = false,
    this.isInterrupted = false,
    this.filesCount = 0,
    this.pendingPlans = const [],
    this.cliAccountId = '',
  });

  final String id;
  final String title;
  final DateTime createdAt;
  final DateTime updatedAt;
  final AgentStatus status;
  final AgentWorkflowPhase currentPhase;
  final String projectName;
  final String projectPath;
  final String source;
  final int contextTokens;
  final String contextModel;
  final String selectedModel;
  final bool pinned;
  final bool isRunning;
  final bool isInterrupted;
  final int filesCount;
  final List<PlanArtifactInfo> pendingPlans;

  /// Tài khoản Claude/Codex sandbox gắn với conversation (`sb-...`); rỗng = tài khoản chính Main.
  /// Server cũ không trả trường này nên mặc định rỗng.
  final String cliAccountId;

  SessionSummary copyWith({
    String? id,
    String? title,
    DateTime? createdAt,
    DateTime? updatedAt,
    AgentStatus? status,
    AgentWorkflowPhase? currentPhase,
    String? projectName,
    String? projectPath,
    String? source,
    int? contextTokens,
    String? contextModel,
    String? selectedModel,
    bool? pinned,
    bool? isRunning,
    bool? isInterrupted,
    int? filesCount,
    List<PlanArtifactInfo>? pendingPlans,
    String? cliAccountId,
  }) {
    return SessionSummary(
      id: id ?? this.id,
      title: title ?? this.title,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      status: status ?? this.status,
      currentPhase: currentPhase ?? this.currentPhase,
      projectName: projectName ?? this.projectName,
      projectPath: projectPath ?? this.projectPath,
      source: source ?? this.source,
      contextTokens: contextTokens ?? this.contextTokens,
      contextModel: contextModel ?? this.contextModel,
      selectedModel: selectedModel ?? this.selectedModel,
      pinned: pinned ?? this.pinned,
      isRunning: isRunning ?? this.isRunning,
      isInterrupted: isInterrupted ?? this.isInterrupted,
      filesCount: filesCount ?? this.filesCount,
      pendingPlans: pendingPlans ?? this.pendingPlans,
      cliAccountId: cliAccountId ?? this.cliAccountId,
    );
  }

  /// Chuyển sang [ConversationSession] rỗng bước (phục vụ tương thích tạm thời với UI sidebar cũ).
  ConversationSession toConversationSession() {
    return ConversationSession(
      id: id,
      title: title,
      createdAt: createdAt,
      updatedAt: updatedAt,
      status: isRunning ? AgentStatus.running : status,
      currentPhase: currentPhase,
      steps: const [],
      subagentLanes: const [],
      filesTouched: const [],
      commandsRun: const [],
      totalInputTokens: 0,
      totalOutputTokens: 0,
      totalCacheTokens: 0,
      projectName: projectName,
      projectPath: projectPath,
      pendingPlans: pendingPlans,
      isInterrupted: isInterrupted,
      source: source,
      contextTokens: contextTokens,
      contextModel: contextModel,
      selectedModel: selectedModel,
      pinned: pinned,
    );
  }

  factory SessionSummary.fromConversationSession(ConversationSession session) {
    return SessionSummary(
      id: session.id,
      title: session.title,
      createdAt: session.createdAt,
      updatedAt: session.updatedAt,
      status: session.status,
      currentPhase: session.currentPhase,
      projectName: session.projectName,
      projectPath: session.projectPath,
      source: session.source,
      contextTokens: session.contextTokens,
      contextModel: session.contextModel,
      selectedModel: session.selectedModel,
      pinned: session.pinned,
      isRunning: session.status == AgentStatus.running,
      isInterrupted: session.isInterrupted,
      filesCount: session.filesTouched.length,
      pendingPlans: session.pendingPlans,
    );
  }

  /// Chuyển sang [ConversationSession] chỉ chứa metadata sidebar (không mang `steps`/`lanes`).
  ConversationSession toMetadataSession() {
    return ConversationSession(
      id: id,
      title: title,
      createdAt: createdAt,
      updatedAt: updatedAt,
      status: isRunning && !isInterrupted ? AgentStatus.running : status,
      currentPhase: currentPhase,
      steps: const [],
      subagentLanes: const [],
      filesTouched: const [],
      commandsRun: const [],
      totalInputTokens: 0,
      totalOutputTokens: 0,
      totalCacheTokens: 0,
      projectName: projectName,
      projectPath: projectPath,
      source: source,
      pendingPlans: pendingPlans,
      isInterrupted: isInterrupted,
      contextTokens: contextTokens,
      contextModel: contextModel,
      selectedModel: selectedModel,
      pinned: pinned,
      lanesLoaded: false,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'createdAt': createdAt.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
    'status': status.name,
    'currentPhase': currentPhase.name,
    'projectName': projectName,
    'projectPath': projectPath,
    'source': source,
    'contextTokens': contextTokens,
    'contextModel': contextModel,
    'selectedModel': selectedModel,
    'pinned': pinned,
    'isRunning': isRunning,
    'isInterrupted': isInterrupted,
    'filesCount': filesCount,
    'pendingPlans': pendingPlans.map((e) => e.toJson()).toList(),
  };

  factory SessionSummary.fromJson(Map<String, dynamic> json) {
    final status = AgentStatus.fromName(json['status'] as String?);
    final rawFilesCount = (json['filesCount'] as num?)?.toInt();
    final filesTouchedLen = json['filesTouched'] is List
        ? (json['filesTouched'] as List).length
        : 0;
    return SessionSummary(
      id: '${json['id'] ?? ''}',
      title: '${json['title'] ?? ''}',
      createdAt:
          DateTime.tryParse('${json['createdAt'] ?? ''}') ?? DateTime.now(),
      updatedAt:
          DateTime.tryParse('${json['updatedAt'] ?? ''}') ?? DateTime.now(),
      status: status,
      currentPhase: AgentWorkflowPhase.fromName(
        json['currentPhase'] as String?,
      ),
      projectName: '${json['projectName'] ?? ''}',
      projectPath: '${json['projectPath'] ?? ''}',
      source: '${json['source'] ?? 'agy'}',
      contextTokens: (json['contextTokens'] as num?)?.toInt() ?? 0,
      contextModel: '${json['contextModel'] ?? ''}',
      selectedModel: '${json['selectedModel'] ?? ''}',
      pinned: json['pinned'] == true,
      isRunning: json['isRunning'] == true || status == AgentStatus.running,
      isInterrupted: json['isInterrupted'] == true,
      filesCount: rawFilesCount ?? filesTouchedLen,
      pendingPlans: (json['pendingPlans'] is List)
          ? (json['pendingPlans'] as List)
                .whereType<Map>()
                .map(
                  (e) =>
                      PlanArtifactInfo.fromJson(Map<String, dynamic>.from(e)),
                )
                .toList()
          : const [],
      cliAccountId: '${json['cliAccountId'] ?? ''}'.trim(),
    );
  }
}

/// Cập nhật hoặc chèn một [SessionSummary] vào danh sách sidebar theo thứ tự `updatedAt` mới nhất.
List<SessionSummary> upsertSessionSummary(
  List<SessionSummary> current,
  SessionSummary incoming,
) {
  final next = [
    for (final s in current)
      if (s.id != incoming.id) s,
    incoming,
  ];
  next.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
  return next;
}

/// Xóa một [SessionSummary] khỏi danh sách sidebar theo `id`.
List<SessionSummary> removeSessionSummary(
  List<SessionSummary> current,
  String id,
) {
  return current.where((s) => s.id != id).toList();
}

/// Phản hồi ACK của event `conversation:watch`.
class ConversationWatchAck {
  const ConversationWatchAck({
    required this.ok,
    this.rootId = '',
    this.viewId = '',
    this.mode = 'latest',
    this.throughCursor = '',
    this.syncId = '',
    this.error = '',
    this.errorCode = '',
    this.resetRequired = false,
    this.reason = '',
  });

  final bool ok;
  final String rootId;
  final String viewId;
  final String mode;
  final String throughCursor;
  final String syncId;
  final String error;
  final String errorCode;
  final bool resetRequired;
  final String reason;

  Map<String, dynamic> toJson() => {
    'ok': ok,
    'rootId': rootId,
    'viewId': viewId,
    'mode': mode,
    'throughCursor': throughCursor,
    'syncId': syncId,
    if (error.isNotEmpty) 'error': error,
    if (errorCode.isNotEmpty) 'errorCode': errorCode,
    if (resetRequired) 'resetRequired': resetRequired,
    if (reason.isNotEmpty) 'reason': reason,
  };

  factory ConversationWatchAck.fromJson(Map<String, dynamic> json) {
    final mode = '${json['mode'] ?? 'latest'}';
    return ConversationWatchAck(
      ok: json['ok'] == true,
      rootId: '${json['rootId'] ?? ''}',
      viewId: '${json['viewId'] ?? ''}',
      mode: mode,
      throughCursor: '${json['throughCursor'] ?? ''}',
      syncId: '${json['syncId'] ?? ''}',
      error: '${json['error'] ?? ''}',
      errorCode: '${json['errorCode'] ?? json['code'] ?? ''}',
      resetRequired:
          json['resetRequired'] == true ||
          mode == 'reset' ||
          mode == 'resetRequired',
      reason: '${json['reason'] ?? ''}',
    );
  }
}

/// Một trang kết quả từ `GET /api/conversation/sync?syncId=...&pageToken=...`.
class ConversationSyncPage {
  const ConversationSyncPage({
    required this.ok,
    this.rootId = '',
    this.mode = 'latest',
    this.throughCursor = '',
    this.upserts = const [],
    this.removedStepIds = const [],
    this.session,
    this.stream,
    this.hasStream = false,
    this.hasMore = false,
    this.nextPageToken,
    this.error = '',
    this.errorCode = '',
    this.resetRequired = false,
    this.reason = '',
    this.httpStatus,
  });

  final bool ok;
  final String rootId;
  final String mode;
  final String throughCursor;
  final List<AgentStep> upserts;
  final List<String> removedStepIds;

  /// Metadata của conversation (không mang `steps`); thường có ở trang cuối.
  final ConversationSession? session;

  /// Trạng thái stream tại mốc `throughCursor` (`null` nếu lượt đã kết thúc).
  final ChatTurnStreamState? stream;

  /// `true` khi payload có trường `stream` (kể cả giá trị `null`), giúp xóa stream cũ đã kết thúc.
  final bool hasStream;
  final bool hasMore;
  final String? nextPageToken;
  final String error;
  final String errorCode;
  final bool resetRequired;
  final String reason;
  final int? httpStatus;

  factory ConversationSyncPage.fromJson(
    Map<String, dynamic> json, {
    int? httpStatus,
  }) {
    final upserts = <AgentStep>[];
    if (json['upserts'] is List) {
      for (final item in json['upserts'] as List) {
        if (item is Map) {
          upserts.add(AgentStep.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    final removed = <String>[];
    if (json['removedStepIds'] is List) {
      for (final id in json['removedStepIds'] as List) {
        final s = '$id';
        if (s.isNotEmpty) removed.add(s);
      }
    }
    final rawToken = json['nextPageToken']?.toString();
    final mode = '${json['mode'] ?? 'latest'}';
    final hasStream = json.containsKey('stream');
    final rawStream = json['stream'];
    return ConversationSyncPage(
      ok: json['ok'] == true,
      rootId: '${json['rootId'] ?? ''}',
      mode: mode,
      throughCursor: '${json['throughCursor'] ?? ''}',
      upserts: upserts,
      removedStepIds: removed,
      session: json['session'] is Map
          ? ConversationSession.fromJson(
              Map<String, dynamic>.from(json['session'] as Map),
            )
          : null,
      stream: rawStream is Map
          ? ChatTurnStreamState.fromJson(Map<String, dynamic>.from(rawStream))
          : null,
      hasStream: hasStream,
      hasMore: json['hasMore'] == true,
      nextPageToken: (rawToken != null && rawToken.isNotEmpty)
          ? rawToken
          : null,
      error: '${json['error'] ?? ''}',
      errorCode: '${json['errorCode'] ?? json['code'] ?? ''}',
      resetRequired:
          json['resetRequired'] == true ||
          mode == 'reset' ||
          mode == 'resetRequired',
      reason: '${json['reason'] ?? ''}',
      httpStatus: httpStatus,
    );
  }
}

/// Sự kiện delta phát vào room `conversation:{rootId}` (`conversation:update`).
class ConversationUpdateEvent {
  const ConversationUpdateEvent({
    required this.rootId,
    required this.fromCursor,
    required this.toCursor,
    this.upserts = const [],
    this.removedStepIds = const [],
    this.session,
    this.stream,
    this.hasStream = false,
    this.resetRequired = false,
    this.reason = '',
  });

  final String rootId;
  final String fromCursor;
  final String toCursor;
  final List<AgentStep> upserts;
  final List<String> removedStepIds;
  final ConversationSession? session;
  final ChatTurnStreamState? stream;
  final bool hasStream;
  final bool resetRequired;
  final String reason;

  factory ConversationUpdateEvent.fromJson(Map<String, dynamic> json) {
    final upserts = <AgentStep>[];
    if (json['upserts'] is List) {
      for (final item in json['upserts'] as List) {
        if (item is Map) {
          upserts.add(AgentStep.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    final removed = <String>[];
    if (json['removedStepIds'] is List) {
      for (final id in json['removedStepIds'] as List) {
        final s = '$id';
        if (s.isNotEmpty) removed.add(s);
      }
    }
    final hasStream = json.containsKey('stream');
    final rawStream = json['stream'];
    return ConversationUpdateEvent(
      rootId: '${json['rootId'] ?? ''}',
      fromCursor: '${json['fromCursor'] ?? ''}',
      toCursor: '${json['toCursor'] ?? ''}',
      upserts: upserts,
      removedStepIds: removed,
      session: json['session'] is Map
          ? ConversationSession.fromJson(
              Map<String, dynamic>.from(json['session'] as Map),
            )
          : null,
      stream: rawStream is Map
          ? ChatTurnStreamState.fromJson(Map<String, dynamic>.from(rawStream))
          : null,
      hasStream: hasStream,
      resetRequired: json['resetRequired'] == true,
      reason: '${json['reason'] ?? ''}',
    );
  }
}

/// Sự kiện stream phát vào room `conversation:{rootId}` (`conversation:stream`).
class ConversationStreamEvent {
  const ConversationStreamEvent({
    required this.rootId,
    required this.turnId,
    required this.streamSeq,
    this.stream,
  });

  final String rootId;
  final String turnId;
  final int streamSeq;
  final ChatTurnStreamState? stream;

  factory ConversationStreamEvent.fromJson(Map<String, dynamic> json) {
    final rawStream = json['stream'];
    return ConversationStreamEvent(
      rootId: '${json['rootId'] ?? ''}',
      turnId: '${json['turnId'] ?? ''}',
      streamSeq: (json['streamSeq'] as num?)?.toInt() ?? 0,
      stream: rawStream is Map
          ? ChatTurnStreamState.fromJson(Map<String, dynamic>.from(rawStream))
          : null,
    );
  }
}

/// Phản hồi ACK của event `conversation:head`.
class ConversationHeadAck {
  const ConversationHeadAck({
    required this.ok,
    this.rootId = '',
    this.throughCursor = '',
    this.error = '',
    this.errorCode = '',
  });

  final bool ok;
  final String rootId;
  final String throughCursor;
  final String error;
  final String errorCode;

  factory ConversationHeadAck.fromJson(Map<String, dynamic> json) {
    return ConversationHeadAck(
      ok: json['ok'] == true,
      rootId: '${json['rootId'] ?? ''}',
      throughCursor: '${json['throughCursor'] ?? ''}',
      error: '${json['error'] ?? ''}',
      errorCode: '${json['errorCode'] ?? json['code'] ?? ''}',
    );
  }
}
