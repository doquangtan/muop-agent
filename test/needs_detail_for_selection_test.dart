import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/sessions/domain/selection_detail.dart';

ConversationSession _session(String id, {List<AgentStep> steps = const []}) {
  return ConversationSession(
    id: id,
    title: 'Conv $id',
    createdAt: DateTime(2026, 12, 20, 9),
    updatedAt: DateTime(2026, 12, 20, 10),
    status: AgentStatus.completed,
    currentPhase: AgentWorkflowPhase.contractDiscovery,
    steps: steps,
    subagentLanes: const [],
    filesTouched: const [],
    commandsRun: const [],
    totalInputTokens: 0,
    totalOutputTokens: 0,
    totalCacheTokens: 0,
    source: 'agy',
  );
}

AgentStep _step() {
  return AgentStep(
    stepIndex: 0,
    source: 'USER_EXPLICIT',
    type: 'USER_INPUT',
    status: 'DONE',
    createdAt: DateTime(2026, 12, 20, 9),
    content: 'xin chào',
    thinking: '',
    toolCalls: const [],
    inputTokens: 0,
    outputTokens: 0,
    cacheReadTokens: 0,
    agentName: 'Coordinator',
    phase: AgentWorkflowPhase.contractDiscovery,
    vietnameseTitle: 'Tin nhắn',
    vietnameseDetail: '',
  );
}

void main() {
  final sessions = [_session('a'), _session('b')];

  bool check({
    String? selected = 'a',
    bool newMode = false,
    List<ConversationSession>? list,
    Set<String> loading = const {},
    Set<String> failed = const {},
  }) {
    return needsDetailForSelection(
      selectedId: selected,
      isNewConversationMode: newMode,
      sessions: list ?? sessions,
      loadingIds: loading,
      failedIds: failed,
    );
  }

  test('conversation mặc định chưa có steps thì cần tải chi tiết', () {
    expect(check(), isTrue);
  });

  test('không có conversation được chọn thì không cần', () {
    expect(check(selected: null), isFalse);
  });

  test('đang ở chế độ conversation mới thì không cần', () {
    expect(check(newMode: true), isFalse);
  });

  test('đang tải hoặc đã lỗi thì không tải lại', () {
    expect(check(loading: {'a'}), isFalse);
    expect(check(failed: {'a'}), isFalse);
  });

  test('conversation đã có steps thì không cần tải lại', () {
    expect(check(list: [_session('a', steps: [_step()])]), isFalse);
  });

  test('conversation không có trong danh sách thì không cần', () {
    expect(check(selected: 'zzz'), isFalse);
  });
}
