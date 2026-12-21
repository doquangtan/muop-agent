import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/agent_map/domain/turn_lanes.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

SubagentLane _lane(
  String id, {
  String parent = 'Coordinator',
  int step = 0,
  DateTime? at,
  bool spawned = true,
  String member = '',
}) {
  return SubagentLane(
    id: id,
    name: id,
    role: '',
    targetRepo: '',
    status: AgentStatus.completed,
    currentPhase: AgentWorkflowPhase.contractDiscovery,
    currentStepIndex: 0,
    currentActionText: '',
    currentToolName: '',
    promptBrief: '',
    steps: const [],
    progress: 1,
    filesModified: const [],
    parentId: parent,
    spawned: spawned,
    spawnStepIndex: step,
    spawnedAt: at,
    memberSource: member,
  );
}

AgentStep _step(int index, DateTime at) {
  return AgentStep(
    stepIndex: index,
    source: 'MODEL',
    type: 'PLANNER_RESPONSE',
    status: 'DONE',
    createdAt: at,
    content: '',
    thinking: '',
    toolCalls: const [],
    inputTokens: 0,
    outputTokens: 0,
    cacheReadTokens: 0,
    agentName: 'Coordinator',
    phase: AgentWorkflowPhase.contractDiscovery,
    vietnameseTitle: '',
    vietnameseDetail: '',
  );
}

void main() {
  final t0 = DateTime.utc(2026, 12, 21, 10);
  final t1 = DateTime.utc(2026, 12, 21, 10, 5);
  final t2 = DateTime.utc(2026, 12, 21, 11);

  // Lượt đi từ 10:00 tới 10:05 (bước 4..6)
  final span = turnSpan(
    agentSteps: [_step(4, t0), _step(6, t1)],
    userStep: AgentStep(
      stepIndex: 3,
      source: 'USER_EXPLICIT',
      type: 'USER_INPUT',
      status: 'DONE',
      createdAt: t0,
      content: 'hỏi',
      thinking: '',
      toolCalls: const [],
      inputTokens: 0,
      outputTokens: 0,
      cacheReadTokens: 0,
      agentName: 'user',
      phase: AgentWorkflowPhase.contractDiscovery,
      vietnameseTitle: '',
      vietnameseDetail: '',
    ),
  );

  test('lấy lane được gọi trong khoảng thời gian của lượt', () {
    final lanes = [
      _lane('trong', at: t0.add(const Duration(minutes: 2))),
      _lane('lượt-khác', at: t2),
    ];
    expect(lanesForTurn(lanes, span).map((l) => l.id), ['trong']);
  });

  test('lane của thành viên khác trùng số bước nhưng ngoài khoảng bị loại', () {
    // Antigravity có bước 5 trùng với bước của lượt Claude, nhưng gọi lúc 11:00
    final lanes = [_lane('agy-sub', step: 5, at: t2)];
    expect(lanesForTurn(lanes, span), isEmpty);
  });

  test('cháu của lane đã chọn đi kèm dù thời điểm nằm ngoài khoảng', () {
    final lanes = [
      _lane('sub', at: t0.add(const Duration(minutes: 1))),
      _lane('cháu', parent: 'sub', at: t2),
    ];
    expect(lanesForTurn(lanes, span).map((l) => l.id), ['sub', 'cháu']);
  });

  test('Coordinator và lane không phải lần gọi không được tính', () {
    final lanes = [
      _lane('Coordinator', at: t0, spawned: true),
      _lane('suy-đoán', at: t0, spawned: false),
    ];
    expect(lanesForTurn(lanes, span), isEmpty);
  });

  test('dữ liệu cũ không có thời điểm: dùng bước gọi', () {
    final lanes = [_lane('cũ', step: 4)];
    expect(lanesForTurn(lanes, span).map((l) => l.id), ['cũ']);
  });

  test('lượt Claude không lấy lane của thành viên agy trong cùng khoảng thời gian', () {
    final claudeSpan = TurnSpan(
      stepIndices: const {},
      start: t0,
      end: t1,
      provider: 'claude',
    );
    final lanes = [
      _lane('claude-sub', at: t0.add(const Duration(minutes: 1)), member: 'claude-cli'),
      _lane('agy-sub', at: t0.add(const Duration(minutes: 2)), member: 'agy'),
    ];
    expect(lanesForTurn(lanes, claudeSpan).map((l) => l.id), ['claude-sub']);
  });

  test('provider của lượt lấy từ model của bước agent', () {
    expect(providerOfModel('claude-haiku-5-5'), 'claude');
    expect(providerOfModel('gemini-helium-high'), 'agy');
    expect(providerOfSource('claude-cli'), 'claude');
    expect(providerOfSource('agy'), 'agy');
  });
}
