part of '../chat_canvas_view.dart';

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

  List<AgentStep> get trajectorySteps {
    return agentSteps
        .where((s) => s.thinking.trim().isNotEmpty || s.toolCalls.isNotEmpty)
        .toList();
  }

  /// Danh sách bước mới nhất từ tool `update_steps` trong lượt AI này.
  List<ChecklistStepItem> get latestChecklistSteps {
    return extractLatestChecklistSteps(agentSteps);
  }

  int get totalToolCount {
    var count = 0;
    for (final s in agentSteps) {
      count += s.toolCalls.length;
    }
    return count;
  }

  int get totalThoughtCount {
    var count = 0;
    for (final s in agentSteps) {
      if (s.thinking.trim().isNotEmpty) count++;
    }
    return count;
  }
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
