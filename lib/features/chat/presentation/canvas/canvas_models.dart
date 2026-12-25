part of '../chat_canvas_view.dart';

/// Đường dẫn file ảnh mà server cho phép đọc qua `/api/chat/attachment` (png, jpg, jpeg, webp)
bool isImageFilePath(String path) {
  final dot = path.lastIndexOf('.');
  if (dot < 0) return false;
  const exts = {'png', 'jpg', 'jpeg', 'webp'};
  return exts.contains(path.substring(dot + 1).toLowerCase());
}

Iterable<String> _actionImageUrls(AgentStep step) sync* {
  if (step.imageUrls.isNotEmpty) {
    yield* step.imageUrls;
    return;
  }
  for (final call in step.toolCalls) {
    if (call.imageUrls.isNotEmpty) {
      yield* call.imageUrls;
      continue;
    }
    final url = _toolImageUrl(call);
    if (url != null) yield url;
  }
}

String? _toolImageUrl(ToolCallInfo call) {
  final raw = call.targetPath ?? call.args['image_url'] ?? call.args['path'];
  if (raw is! String || raw.isEmpty) return null;
  if (raw.startsWith('/api/chat/attachment?') ||
      raw.startsWith('/api/bridge/attachment?')) {
    return raw;
  }
  final uri = Uri.tryParse(raw);
  if (uri == null || (uri.hasScheme && uri.scheme != 'file')) return null;
  final file = uri.scheme == 'file' ? '/${uri.pathSegments.join('/')}' : raw;
  if (!isImageFilePath(file)) return null;
  return '/api/chat/attachment?path=${Uri.encodeQueryComponent(file)}';
}

class _ChatTurnGroup {
  _ChatTurnGroup({
    required this.turnIndex,
    this.userStep,
    required this.agentSteps,
    required this.groupedFiles,
  });

  final int turnIndex;
  final AgentStep? userStep;
  final List<AgentStep> agentSteps;
  final List<GroupedFileChange> groupedFiles;

  /// Mốc bắt đầu của lượt kế tiếp (gán sau khi nhóm xong). `null` = lượt cuối.
  DateTime? nextTurnStart;

  /// Ảnh từ kết quả công cụ được ưu tiên vì tệp tạm có thể đã bị ghi đè.
  /// Các bước chỉ có đường dẫn (agy, Claude, Codex cũ) vẫn dùng API đọc tệp.
  late final List<String> responseImageUrls = <String>{
    for (final step in agentSteps)
      if (step.type != 'USER_INPUT') ..._actionImageUrls(step),
  }.toList();

  String get finalAgentResponse {
    for (int i = agentSteps.length - 1; i >= 0; i--) {
      final s = agentSteps[i];
      if (s.type == 'PLANNER_RESPONSE' && s.content.trim().isNotEmpty) {
        return s.content.trim();
      }
    }
    return '';
  }

  /// Bước agent kèm câu hỏi (`ask_question`) có nội dung khác bước trả lời cuối, ví dụ kế hoạch
  /// trình bày trước khi hỏi duyệt. Bước cuối chỉ tóm tắt nên phải hiện riêng trong thẻ AI.
  List<AgentStep> get questionResponseSteps {
    final finalText = finalAgentResponse;
    return agentSteps
        .where(
          (s) =>
              s.type == 'PLANNER_RESPONSE' &&
              s.content.trim().isNotEmpty &&
              s.content.trim() != finalText &&
              s.toolCalls.any((t) => isAskQuestionTool(t.name)),
        )
        .toList();
  }

  /// Câu hỏi đang chờ người dùng trả lời: bước hỏi gần nhất của lượt, và sau nó chỉ có các bước
  /// kết quả công cụ (ví dụ "Step was canceled" khi lượt bị dừng hoặc gián đoạn). Nếu có tin người
  /// dùng (đã trả lời) hoặc phản hồi khác của mô hình thì câu hỏi không còn chờ nữa.
  /// Không yêu cầu bước hỏi phải là bước cuối: agy ghi thêm bước kết quả sau câu hỏi.
  List<AskQuestion> get pendingAskQuestions {
    for (var i = agentSteps.length - 1; i >= 0; i--) {
      final step = agentSteps[i];
      if (step.type == 'USER_INPUT') return const [];
      if (step.type != 'PLANNER_RESPONSE') continue;
      for (final t in step.toolCalls) {
        if (isAskQuestionTool(t.name)) return parseAskQuestions(t.args);
      }
      // Bỏ qua bước rỗng/chỉ có thinking chưa có nội dung trả lời hay tool khác
      if (step.content.trim().isEmpty && step.toolCalls.isEmpty) continue;
      return const [];
    }
    return const [];
  }

  /// Mọi tương tác của model trong lượt (không lọc theo loại), hiện trong dialog actions
  List<TurnAction> get actions => buildTurnActions(agentSteps);

  /// Danh sách bước mới nhất từ tool `update_steps` trong lượt AI này.
  List<ChecklistStepItem> get latestChecklistSteps {
    return extractLatestChecklistSteps(agentSteps);
  }

  /// Tổng input token của các bước AI trong lượt này.
  int get totalInputTokens =>
      agentSteps.fold<int>(0, (sum, s) => sum + s.inputTokens);

  /// Tổng output token của các bước AI trong lượt này.
  int get totalOutputTokens =>
      agentSteps.fold<int>(0, (sum, s) => sum + s.outputTokens);

  /// Tổng cache read token của các bước AI trong lượt này.
  int get totalCacheTokens =>
      agentSteps.fold<int>(0, (sum, s) => sum + s.cacheReadTokens);
}

enum _ChatBlockKind {
  turnSpacing,
  liveStreaming,
  outgoingBubble,
  aiTurnCard,
  userPromptBubble,
  loadMoreBanner,
}

class _ParsedResponseSegment {
  const _ParsedResponseSegment({
    required this.isCode,
    required this.language,
    required this.text,
  });

  final bool isCode;
  final String language;
  final String text;
}

/// Đại diện cho 1 phần tử phẳng (flat item) được render trực tiếp bởi ListView.builder
/// giúp danh sách cuộn mượt 60/120fps mà không phải dựng các Widget cây khổng lồ.
class _ChatFlatBlock {
  const _ChatFlatBlock({
    required this.kind,
    required this.keyId,
    this.turn,
    this.stream,
    this.outgoing,
    this.isLastTurn = false,
    this.waitingForNewTurn = false,
    this.remainingCount = 0,
    this.loadedCount = 0,
    this.totalTurnsCount = 0,
  });

  final _ChatBlockKind kind;
  final String keyId;
  final _ChatTurnGroup? turn;
  final ChatTurnStreamState? stream;
  final OutgoingMessage? outgoing;
  final bool isLastTurn;
  final bool waitingForNewTurn;
  final int remainingCount;
  final int loadedCount;
  final int totalTurnsCount;
}

class _CollapsedPromptLayout {
  const _CollapsedPromptLayout({
    required this.exceedsFiveLines,
    required this.hiddenLines,
    required this.collapsedText,
  });

  final bool exceedsFiveLines;
  final int hiddenLines;
  final String collapsedText;
}
