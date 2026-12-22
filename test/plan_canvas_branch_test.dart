import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Nhánh hiển thị yêu cầu quyền trong lượt cuối: `ExitPlanMode` dùng thẻ kế hoạch,
/// các tool khác vẫn dùng thẻ quyền thường (không để lộ JSON của kế hoạch).
void main() {
  AgentStep step(int index, String type, String content) => AgentStep(
    stepIndex: index,
    source: type == 'USER_INPUT' ? 'USER_EXPLICIT' : 'MODEL',
    type: type,
    status: 'DONE',
    createdAt: DateTime(2026, 12, 22, 9, 0, index),
    content: content,
    thinking: '',
    toolCalls: const [],
    inputTokens: 0,
    outputTokens: 0,
    cacheReadTokens: 0,
    agentName: 'Coordinator',
    phase: AgentWorkflowPhase.contractDiscovery,
    vietnameseTitle: 'Trả lời',
    vietnameseDetail: '',
  );

  final session = ConversationSession(
    id: 'cid-plan-ui',
    title: 'Test plan',
    createdAt: DateTime(2026, 12, 22, 9),
    updatedAt: DateTime(2026, 12, 22, 9, 5),
    status: AgentStatus.running,
    currentPhase: AgentWorkflowPhase.contractDiscovery,
    steps: [
      step(0, 'USER_INPUT', '/plan lập kế hoạch'),
      step(1, 'MODEL', 'Tôi đã lập kế hoạch xong.'),
    ],
    subagentLanes: const [],
    filesTouched: const [],
    commandsRun: const [],
    totalInputTokens: 0,
    totalOutputTokens: 0,
    totalCacheTokens: 0,
    source: 'claude-cli',
  );

  ChatTurnStreamState streamWith(PermissionRequest request) => ChatTurnStreamState(
    conversationId: 'cid-plan-ui',
    projectPath: '/tmp',
    userPrompt: '/plan lập kế hoạch',
    streamingText: 'Tôi đã lập kế hoạch xong.',
    isRunning: true,
    activeStepType: 'tool_use',
    startedAt: DateTime(2026, 12, 22, 9, 0),
    permissionRequest: request,
  );

  Future<void> pump(WidgetTester tester, ChatTurnStreamState stream) async {
    tester.view.physicalSize = const Size(1400, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: ChatCanvasView(
            session: session,
            projects: const <ProjectWorkspace>[],
            selectedProject: null,
            availableAgents: const ['Coordinator'],
            availableModels: const ['claude-cli:claude-haiku-5-5'],
            quotaScope: 'claude',
            quotaReports: const {},
            selectedAgent: 'Coordinator',
            selectedModel: 'claude-cli:claude-haiku-5-5',
            isNewConversationMode: false,
            isSending: false,
            activeStream: stream,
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
            onAnswerPermission: (_, _) async => null,
            onAnswerPlan: (_, _, _) async => null,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('ExitPlanMode trong lượt cuối hiện thẻ kế hoạch, không hiện thẻ quyền thường', (
    tester,
  ) async {
    await pump(
      tester,
      streamWith(
        PermissionRequest(
          requestId: 'plan-ui-1',
          toolName: 'ExitPlanMode',
          input: const {'plan': '# Kế hoạch\n\n- Bước 1: tạo file'},
          createdAt: DateTime(2026, 12, 22, 9, 4),
        ),
      ),
    );
    expect(find.byKey(const Key('plan-permission-card')), findsOneWidget);
    expect(find.byKey(const Key('permission-request-card')), findsNothing);
    expect(find.textContaining('Bước 1: tạo file'), findsOneWidget);
  });

  testWidgets('tool khác (Bash) vẫn hiện thẻ quyền thường, không hiện thẻ kế hoạch', (
    tester,
  ) async {
    await pump(
      tester,
      streamWith(
        PermissionRequest(
          requestId: 'bash-ui-1',
          toolName: 'Bash',
          input: const {'command': 'ls -la'},
          createdAt: DateTime(2026, 12, 22, 9, 4),
        ),
      ),
    );
    expect(find.byKey(const Key('permission-request-card')), findsOneWidget);
    expect(find.byKey(const Key('plan-permission-card')), findsNothing);
  });
}
