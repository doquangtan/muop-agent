import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/chat/domain/turn_actions.dart';
import 'package:muop_agent/features/chat/domain/turn_pm_touch.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

ToolCallInfo _agyCall(String tool, Object args) => ToolCallInfo(
  name: 'call_mcp_tool',
  args: {
    'ServerName': 'muop-agent',
    'ToolName': tool,
    'Arguments': args,
  },
  summaryLabel: tool,
  repoTag: '',
);

ToolCallInfo _claudeCall(String tool, Map<String, dynamic> args) => ToolCallInfo(
  name: 'mcp__muop-agent__$tool',
  args: args,
  summaryLabel: tool,
  repoTag: '',
);

AgentStep _step(int index, List<ToolCallInfo> calls) => AgentStep(
  stepIndex: index,
  source: 'MODEL',
  type: 'PLANNER_RESPONSE',
  status: 'DONE',
  createdAt: DateTime.utc(2026, 12, 25, 9, index),
  content: '',
  thinking: '',
  toolCalls: calls,
  inputTokens: 0,
  outputTokens: 0,
  cacheReadTokens: 0,
  agentName: 'Coordinator',
  model: 'claude-haiku-5-5',
  phase: AgentWorkflowPhase.contractDiscovery,
  vietnameseTitle: '',
  vietnameseDetail: '',
);

PmPlan _plan(String id, List<String> taskIds) => PmPlan(
  planId: id,
  rootConversationId: 'root',
  parentConversationId: 'root',
  projectPath: '/tmp/pm',
  goal: 'g',
  status: 'executing',
  createdAt: '2026-12-25T08:00:00.000Z',
  tasks: [
    for (final t in taskIds)
      PmPlanTask(
        id: t,
        title: t,
        role: 'dev',
        prompt: 'p',
        status: 'running',
        taskId: 'task-$t',
      ),
  ],
);

void main() {
  test('agy gửi Arguments dạng chuỗi JSON cho cả tool sửa và tool đọc', () {
    final actions = buildTurnActions([
      _step(1, [
        _agyCall('pm_edit_plan', '{"planId":"plan-a","tasks":[{"id":"T3"}]}'),
        _agyCall('delegate_reply', '{"taskId":"task-T2"}'),
        _agyCall('pm_next_event', '{"parentConversationId":"root"}'),
      ]),
    ]);
    final changes = pmTouchOfActions(actions);
    expect(changes.planIds, {'plan-a'});
    expect(changes.taskIds, {'task-T2'});
    expect(changes.parentIds, isEmpty);
    expect(pmTouchOfActions(actions, includeReads: true).parentIds, {'root'});
  });

  test('agy cắt Arguments chỉ giữ mã đầy đủ ở cấp ngoài cùng', () {
    final actions = buildTurnActions([
      _step(1, [
        _agyCall(
          'pm_edit_plan',
          '{"assumptions":["a,b"],"planId":"plan-a","tasks":'
              '[{"taskId":"nested","prompt":"x,y\n<truncated 14936 bytes>',
        ),
        _agyCall('pm_edit_plan', '{"planId":"partial\n<truncated 42 bytes>'),
        _agyCall('pm_edit_plan', '{"planId":"broken",oops'),
        _agyCall('pm_edit_plan', '["plan-b"]'),
      ]),
    ]);
    final changes = pmTouchOfActions(actions);
    expect(changes.planIds, {'plan-a'});
    expect(changes.taskIds, isEmpty);
  });

  test('agy: tool PM thay đổi trạng thái lấy planId từ Arguments', () {
    final touch = pmTouchOfActions(
      buildTurnActions([
        _step(1, [
          _agyCall('pm_add_task', {'planId': 'plan-a', 'task': {}}),
        ]),
      ]),
    );
    expect(touch.planIds, {'plan-a'});
    expect(touch.taskIds, isEmpty);
    expect(touch.isEmpty, isFalse);
  });

  test('Claude: tên mcp__muop-agent__<tool> được nhận diện', () {
    final touch = pmTouchOfActions(
      buildTurnActions([
        _step(1, [
          _claudeCall('pm_skip_task', {
            'planId': 'plan-b',
            'planTaskId': 'T2',
            'reason': 'x',
            'unblockDependents': false,
          }),
        ]),
      ]),
    );
    expect(touch.planIds, {'plan-b'});
  });

  test('delegate_start/reply/cancel chỉ có taskId: trả về taskIds', () {
    final touch = pmTouchOfActions(
      buildTurnActions([
        _step(1, [
          _claudeCall('delegate_reply', {'taskId': 'task-T1', 'prompt': 'tiếp'}),
          _agyCall('delegate_cancel', {'taskId': 'task-T2'}),
        ]),
      ]),
    );
    expect(touch.planIds, isEmpty);
    expect(touch.taskIds, {'task-T1', 'task-T2'});
  });

  test('tool chỉ đọc và tool nhận sự kiện không tác động kế hoạch', () {
    final touch = pmTouchOfActions(
      buildTurnActions([
        _step(1, [
          _agyCall('delegate_plan_status', {'planId': 'plan-r'}),
          _claudeCall('delegate_status', {'taskId': 'task-r'}),
          _claudeCall('delegate_quota', {'parentConversationId': 'root'}),
          _agyCall('pm_next_event', {'parentConversationId': 'root', 'afterSeq': 3}),
        ]),
      ]),
    );
    expect(touch.isEmpty, isTrue);
  });

  test('tool không thuộc muop-agent hoặc không phải PM bị bỏ qua', () {
    final touch = pmTouchOfActions(
      buildTurnActions([
        _step(1, [
          _agyCall('run_command', {'planId': 'plan-x'}),
          _claudeCall('verify_start', {'planId': 'plan-x'}),
          ToolCallInfo(
            name: 'call_mcp_tool',
            args: const {'ServerName': 'other', 'ToolName': 'pm_add_task', 'Arguments': {'planId': 'plan-y'}},
            summaryLabel: 'x',
            repoTag: '',
          ),
          ToolCallInfo(
            name: 'Edit',
            args: const {'planId': 'plan-z'},
            summaryLabel: 'x',
            repoTag: '',
          ),
        ]),
      ]),
    );
    expect(touch.isEmpty, isTrue);
  });

  test('matches: khớp theo planId hoặc theo taskId của task trong kế hoạch', () {
    const touch = PmToolTouch(planIds: {'plan-a'}, taskIds: {'task-T9'});
    expect(touch.matches(_plan('plan-a', const [])), isTrue);
    expect(touch.matches(_plan('plan-b', const ['T9'])), isTrue);
    expect(touch.matches(_plan('plan-b', const ['T1'])), isFalse);
  });
}
