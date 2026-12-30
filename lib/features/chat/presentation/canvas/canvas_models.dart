part of '../chat_canvas_view.dart';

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
    final url = toolImageUrl(call);
    if (url != null) yield url;
  }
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

  /// Toàn bộ các phản hồi văn bản (`PLANNER_RESPONSE`) của AI trong lượt này, ghép theo đúng
  /// thứ tự thời gian (ngăn cách bằng dòng trống) và bỏ trùng lặp liên tiếp.
  String get finalAgentResponse {
    final parts = <String>[];
    for (final s in agentSteps) {
      if (s.type != 'PLANNER_RESPONSE') continue;
      final text = s.content.trim();
      if (text.isEmpty) continue;
      if (parts.isNotEmpty && parts.last == text) continue;
      parts.add(text);
    }
    return parts.join('\n\n');
  }

  /// Bước agent kèm câu hỏi (`ask_question`) có nội dung văn bản, dùng bổ sung khi đang live stream
  /// thường và `liveText` chưa chứa nội dung bước hỏi đó. Khi stream kết thúc, các bước này đã nằm
  /// trong [finalAgentResponse] theo đúng thứ tự thời gian.
  List<AgentStep> get questionResponseSteps {
    return agentSteps
        .where(
          (s) =>
              s.type == 'PLANNER_RESPONSE' &&
              s.content.trim().isNotEmpty &&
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
  late final List<TurnAction> actions = buildTurnActions(agentSteps);

  // Nhóm được thay mới khi bước thay đổi. Tránh giải mã lại JSON của mọi
  // lượt mỗi lần dựng chip hoặc tìm vị trí thẻ trong lúc stream.
  late final PmToolTouch pmChanges = pmTouchOfActions(actions);
  late final PmToolTouch pmReferences = pmTouchOfActions(
    actions,
    includeReads: true,
  );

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
