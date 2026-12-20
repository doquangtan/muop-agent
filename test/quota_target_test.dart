import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

AgentStep _step({
  required int index,
  required String type,
  String model = '',
  String provider = '',
}) {
  return AgentStep(
    stepIndex: index,
    source: type == 'USER_INPUT' ? 'USER' : 'MODEL',
    type: type,
    status: 'DONE',
    createdAt: DateTime(2026, 12, 20, 14, index),
    content: 'text',
    thinking: '',
    toolCalls: const [],
    inputTokens: 0,
    outputTokens: 0,
    cacheReadTokens: 0,
    agentName: 'Coordinator',
    phase: AgentWorkflowPhase.contractDiscovery,
    vietnameseTitle: '',
    vietnameseDetail: '',
    model: model,
    provider: provider,
  );
}

ConversationSession _session({
  String source = 'claude-cli',
  List<AgentStep> steps = const [],
}) {
  return ConversationSession(
    id: 'conv-1',
    title: 'Phiên thử nghiệm',
    createdAt: DateTime(2026, 12, 20),
    updatedAt: DateTime(2026, 12, 20),
    status: AgentStatus.completed,
    currentPhase: AgentWorkflowPhase.completed,
    steps: steps,
    subagentLanes: const [],
    filesTouched: const [],
    commandsRun: const [],
    totalInputTokens: 0,
    totalOutputTokens: 0,
    totalCacheTokens: 0,
    source: source,
  );
}

void main() {
  group('resolveQuotaTarget', () {
    test('màn chung không chọn conversation trả scope rỗng', () {
      final target = resolveQuotaTarget(
        session: null,
        activeStream: null,
        isNewConversationMode: false,
        selectedModel: 'claude-cli:claude-sonnet-5-5',
      );
      expect(target.scope, '');
    });

    test('lượt cuối của conversation ghép là agy thì hiện quota agy dù root là claude-cli', () {
      final sess = _session(
        source: 'claude-cli',
        steps: [
          _step(index: 1, type: 'USER_INPUT'),
          _step(
            index: 2,
            type: 'PLANNER_RESPONSE',
            model: 'claude-haiku-5-5',
            provider: 'claude-cli',
          ),
          _step(index: 3, type: 'USER_INPUT'),
          _step(
            index: 4,
            type: 'PLANNER_RESPONSE',
            model: 'Gemini Hydrogen (High)',
            provider: 'agy',
          ),
        ],
      );

      final target = resolveQuotaTarget(
        session: sess,
        activeStream: null,
        isNewConversationMode: false,
        selectedModel: 'claude-cli:claude-sonnet-5-5',
      );
      expect(target.scope, kQuotaProviderAgy);
      expect(target.model, 'Gemini Hydrogen (High)');
    });

    test('lượt cuối agy chạy model Claude vẫn dùng quota agy nhờ step.provider', () {
      final sess = _session(
        source: 'claude-cli',
        steps: [
          _step(
            index: 1,
            type: 'PLANNER_RESPONSE',
            model: 'claude-opus-5-5-high',
            provider: 'agy',
          ),
        ],
      );

      final target = resolveQuotaTarget(
        session: sess,
        activeStream: null,
        isNewConversationMode: false,
        selectedModel: 'claude-cli:claude-sonnet-5-5',
      );
      expect(target.scope, kQuotaProviderAgy);
      expect(target.model, 'claude-opus-5-5-high');
    });

    test('stream đang chạy ưu tiên hơn lượt cũ trong lịch sử', () {
      final sess = _session(
        source: 'claude-cli',
        steps: [
          _step(
            index: 1,
            type: 'PLANNER_RESPONSE',
            model: 'claude-haiku-5-5',
            provider: 'claude-cli',
          ),
        ],
      );
      final stream = ChatTurnStreamState(
        conversationId: 'conv-1',
        projectPath: '/tmp',
        userPrompt: 'Tiếp tục',
        streamingText: '',
        isRunning: true,
        activeStepType: 'thinking',
        startedAt: DateTime(2026, 12, 20, 15),
        provider: 'agy',
        model: 'agy:gemini-4-hydrogen-high',
      );

      final target = resolveQuotaTarget(
        session: sess,
        activeStream: stream,
        isNewConversationMode: false,
        selectedModel: 'claude-cli:claude-sonnet-5-5',
      );
      expect(target.scope, kQuotaProviderAgy);
      expect(target.model, 'agy:gemini-4-hydrogen-high');
    });

    test('không có lượt phản hồi nào thì dùng model đang chọn ở chatbox', () {
      final emptySess = _session(
        source: 'claude-cli',
        steps: [_step(index: 1, type: 'USER_INPUT')],
      );

      final agyTarget = resolveQuotaTarget(
        session: emptySess,
        activeStream: null,
        isNewConversationMode: false,
        selectedModel: 'agy:gemini-4-neon-high',
      );
      expect(agyTarget.scope, kQuotaProviderAgy);
      expect(agyTarget.model, 'agy:gemini-4-neon-high');

      final peerClaudeTarget = resolveQuotaTarget(
        session: null,
        activeStream: null,
        isNewConversationMode: true,
        selectedModel: 'peer:claude-cli:claude-sonnet-5-5',
      );
      expect(peerClaudeTarget.scope, 'peer:claude');
      expect(peerClaudeTarget.model, 'peer:claude-cli:claude-sonnet-5-5');
    });
  });
}
