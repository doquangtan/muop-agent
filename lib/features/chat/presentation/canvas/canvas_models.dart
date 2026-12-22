part of '../chat_canvas_view.dart';

/// Đường dẫn file ảnh mà server cho phép đọc qua `/api/chat/attachment` (png, jpg, jpeg, webp)
bool isImageFilePath(String path) {
  final dot = path.lastIndexOf('.');
  if (dot < 0) return false;
  const exts = {'png', 'jpg', 'jpeg', 'webp'};
  return exts.contains(path.substring(dot + 1).toLowerCase());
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

  /// Ảnh của lượt AI, lấy từ danh sách tool của các bước trả lời: tham số đường dẫn của tool call
  /// (`read_file` của agy, `Read` của Claude) khi đường dẫn là file ảnh. Theo thứ tự xuất hiện, không trùng.
  /// Chỉ dựng URL; server kiểm tra quyền đọc file. Hiện ở đầu thẻ AI, giống ảnh người dùng gửi.
  List<String> get responseImageUrls {
    final urls = <String>[];
    for (final step in agentSteps) {
      if (step.type == 'USER_INPUT') continue;
      for (final call in step.toolCalls) {
        final path = call.targetPath;
        if (path == null || !isImageFilePath(path)) continue;
        final url =
            '/api/chat/attachment?path=${Uri.encodeQueryComponent(path)}';
        if (!urls.contains(url)) urls.add(url);
      }
    }
    return urls;
  }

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
