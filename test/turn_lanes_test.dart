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

  test(
    'lượt Claude không lấy lane của thành viên agy trong cùng khoảng thời gian',
    () {
      final claudeSpan = TurnSpan(
        stepIndices: const {},
        start: t0,
        end: t1,
        provider: 'claude',
      );
      final lanes = [
        _lane(
          'claude-sub',
          at: t0.add(const Duration(minutes: 1)),
          member: 'claude-cli',
        ),
        _lane('agy-sub', at: t0.add(const Duration(minutes: 2)), member: 'agy'),
      ];
      expect(lanesForTurn(lanes, claudeSpan).map((l) => l.id), ['claude-sub']);
    },
  );

  test('provider của lượt lấy từ model của bước agent', () {
    expect(providerOfModel('claude-haiku-5-5'), 'claude');
    expect(providerOfModel('gemini-helium-high'), 'agy');
    expect(providerOfSource('claude-cli'), 'claude');
    expect(providerOfSource('agy'), 'agy');
  });
  test('sub-agent duyệt kế hoạch chạy trong khe giữa hai lượt thuộc lượt đã lập kế hoạch', () {
    // Lượt A 10:00–10:05, lượt B bắt đầu 11:00. Sub-agent được gọi lúc 10:30 (khi duyệt kế hoạch)
    final spanA = TurnSpan(
      stepIndices: const {},
      start: t0,
      end: t1,
      nextStart: t2,
    );
    final lanes = [_lane('gap', at: DateTime.utc(2026, 12, 21, 10, 30))];
    expect(lanesForTurn(lanes, spanA).map((l) => l.id), ['gap']);
    // Lượt cuối (không có lượt kế tiếp) không nhận khe sau nó
    final lastSpan = TurnSpan(stepIndices: const {}, start: t0, end: t1);
    expect(lanesForTurn(lanes, lastSpan), isEmpty);
  });

  test('lượt cuối: kế hoạch nộp trong giây cuối (transcript cắt phần lẻ giây) vẫn thuộc lượt', () {
    // Bước cuối 15:19:17.000, kế hoạch tạo 15:19:17.400 (đã gặp thật: thẻ duyệt PM biến mất)
    final end = DateTime.utc(2026, 12, 30, 15, 19, 17);
    final lastSpan = TurnSpan(
      stepIndices: const {},
      start: DateTime.utc(2026, 12, 30, 15, 18),
      end: end,
    );
    expect(
      atTimeInTurn(DateTime.utc(2026, 12, 30, 15, 19, 17, 400), lastSpan),
      isTrue,
    );
    expect(
      atTimeInTurn(DateTime.utc(2026, 12, 30, 15, 19, 18, 100), lastSpan),
      isFalse,
    );
  });

  test('khe giữa hai lượt không lấy lane gọi sau khi lượt kế tiếp bắt đầu', () {
    final spanA = TurnSpan(
      stepIndices: const {},
      start: t0,
      end: t1,
      nextStart: t2,
    );
    final lanes = [_lane('sau-B', at: t2.add(const Duration(minutes: 5)))];
    expect(lanesForTurn(lanes, spanA), isEmpty);
  });
  test('kịch bản thật: 6 sub-agent duyệt PM sau lượt lập kế hoạch thuộc lượt đó, lượt sau không có', () {
    DateTime u(int h, int m, int sec, [int ms = 0]) =>
        DateTime.utc(2026, 12, 22, h, m, sec, ms);
    AgentStep agent(int index, DateTime at, String model) => AgentStep(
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
      model: model,
      phase: AgentWorkflowPhase.contractDiscovery,
      vietnameseTitle: '',
      vietnameseDetail: '',
    );
    AgentStep user(int index, DateTime at) => AgentStep(
      stepIndex: index,
      source: 'USER_EXPLICIT',
      type: 'USER_INPUT',
      status: 'DONE',
      createdAt: at,
      content: 'x',
      thinking: '',
      toolCalls: const [],
      inputTokens: 0,
      outputTokens: 0,
      cacheReadTokens: 0,
      agentName: 'user',
      phase: AgentWorkflowPhase.contractDiscovery,
      vietnameseTitle: '',
      vietnameseDetail: '',
    );
    const haiku = 'claude-haiku-5-5';
    final userA = user(0, u(3, 27, 32, 797));
    final agentsA = [
      agent(1, u(3, 27, 34, 762), haiku),
      agent(6, u(3, 27, 48), haiku),
    ];
    final userB = user(7, u(3, 29, 5));
    final agentsB = [
      agent(8, u(3, 29, 6), haiku),
      agent(12, u(3, 29, 9, 472), haiku),
    ];
    final nextStartA = userB.createdAt;

    final spanA = turnSpan(
      agentSteps: agentsA,
      userStep: userA,
      nextStart: nextStartA,
    );
    final spanB = turnSpan(agentSteps: agentsB, userStep: userB);
    final delegated = [
      for (final (id, at) in [
        ('T1', u(3, 28, 4, 506)),
        ('T2', u(3, 28, 5, 135)),
        ('T3', u(3, 28, 14, 381)),
        ('T4', u(3, 28, 17, 893)),
        ('T5', u(3, 28, 22, 40)),
        ('T6', u(3, 28, 44, 701)),
      ])
        _lane(id, at: at, member: 'claude-cli'),
    ];
    expect(lanesForTurn(delegated, spanA).map((l) => l.id).toList(), [
      'T1',
      'T2',
      'T3',
      'T4',
      'T5',
      'T6',
    ]);
    expect(lanesForTurn(delegated, spanB), isEmpty);
  });
}
