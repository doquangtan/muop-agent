import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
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

ModelQuotaBucket _bucket(String window, double fraction) => ModelQuotaBucket(
      bucketId: window,
      displayName: window == '5h' ? '5 giờ' : 'Tuần',
      description: '',
      window: window,
      remainingFraction: fraction,
      remainingPercent: fraction * 100,
      resetTime: '',
    );

void main() {
  group('resolveQuotaTarget', () {
    test('luôn lấy quota theo model đang chọn ở chatbox (máy chính & máy bridge)', () {
      final agy = resolveQuotaTarget(
        selectedModel: 'agy:gemini-4-hydrogen-high',
      );
      expect(agy.scope, kQuotaProviderAgy);
      expect(agy.model, 'agy:gemini-4-hydrogen-high');

      final claude = resolveQuotaTarget(
        selectedModel: 'claude-cli:claude-sonnet-5-5',
      );
      expect(claude.scope, kQuotaProviderClaude);
      expect(claude.model, 'claude-cli:claude-sonnet-5-5');

      final peerAgy = resolveQuotaTarget(
        selectedModel: 'peer:agy:gemini-4-neon-high',
      );
      expect(peerAgy.scope, 'peer:agy');
      expect(peerAgy.model, 'peer:agy:gemini-4-neon-high');

      final peerClaude = resolveQuotaTarget(
        selectedModel: 'peer:claude-cli:claude-sonnet-5-5',
      );
      expect(peerClaude.scope, 'peer:claude');
      expect(peerClaude.model, 'peer:claude-cli:claude-sonnet-5-5');
    });

    test('providerLabel phân biệt máy chính và máy phụ', () {
      expect(QuotaReport.missing('claude').providerLabel, 'Claude Code CLI');
      expect(QuotaReport.missing('agy').providerLabel, 'Antigravity (agy)');
      expect(
        QuotaReport.missing('peer:claude').providerLabel,
        'Claude Code CLI (máy phụ)',
      );
      expect(
        QuotaReport.missing('peer:agy').providerLabel,
        'Antigravity (agy) (máy phụ)',
      );
    });
  });

  testWidgets(
    'chatbox luôn hiện quota theo model đang chọn ở chatbox, kể cả trong conversation cũ khác provider/bridge',
    (tester) async {
      final sess = _session(
        source: 'claude-cli',
        steps: [
          _step(index: 0, type: 'USER_INPUT'),
          _step(
            index: 1,
            type: 'PLANNER_RESPONSE',
            model: 'claude-haiku-5-5',
            provider: 'claude-cli',
          ),
        ],
      );

      final selected = 'peer:agy:gemini-4-hydrogen-high';
      final target = resolveQuotaTarget(selectedModel: selected);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: const Color(0xFF00897B),
            brightness: Brightness.light,
          ),
          home: Scaffold(
            body: ChatCanvasView(
              session: sess,
              projects: const <ProjectWorkspace>[],
              selectedProject: null,
              availableAgents: const ['Coordinator'],
              availableModels: const [
                'claude-cli:claude-haiku-5-5',
                'peer:agy:gemini-4-hydrogen-high',
              ],
              quotaScope: target.scope,
              quotaModel: target.model,
              quotaReports: {
                'claude': QuotaReport(
                  provider: 'claude',
                  groups: [
                    ModelQuotaGroup(
                      displayName: 'Claude',
                      description: '',
                      buckets: [_bucket('weekly', 0.11), _bucket('5h', 0.22)],
                    ),
                  ],
                ),
                'peer:agy': QuotaReport(
                  provider: 'agy',
                  groups: [
                    ModelQuotaGroup(
                      displayName: 'Gemini',
                      description: '',
                      buckets: [_bucket('weekly', 0.88), _bucket('5h', 0.99)],
                    ),
                  ],
                ),
              },
              selectedAgent: 'Coordinator',
              selectedModel: selected,
              isNewConversationMode: false,
              isSending: false,
              activeStream: null,
              onSelectProject: (_) {},
              onSelectAgent: (_) {},
              onSelectModel: (_) {},
              onStartNewConversation: () {},
              onSendMessage: (_, _) {},
              onStopTurn: () {},
              onOpenFileBrowser: () {},
              onOpenChangesTab: () {},
              onInspectFileChange: (_, _) {},
              onDownloadFile: (_) {},
              onOpenDownloadedFile: (_) {},
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      // Phải hiện quota của máy bridge (88% / 99%), không hiện quota của conversation Claude cũ (11% / 22%)
      expect(find.textContaining('88%'), findsOneWidget);
      expect(find.textContaining('99%'), findsOneWidget);
      expect(find.textContaining('11%'), findsNothing);
      expect(find.textContaining('22%'), findsNothing);
    },
  );
}
