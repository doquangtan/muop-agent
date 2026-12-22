import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/chat/presentation/plan_permission_card.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Lượt Claude đã trình kế hoạch (`ExitPlanMode`): stream đã dừng (`isRunning = false`) nhưng yêu cầu duyệt
/// vẫn chờ người dùng. Thẻ duyệt phải hiện, không phụ thuộc việc stream còn chạy hay không.
AgentStep _step(int index, String type, DateTime at) {
  return AgentStep(
    stepIndex: index,
    source: type == 'USER_INPUT' ? 'USER_EXPLICIT' : 'MODEL',
    type: type,
    status: 'DONE',
    createdAt: at,
    content: type == 'USER_INPUT' ? '/plan lập kế hoạch' : 'Đã lập kế hoạch.',
    thinking: '',
    toolCalls: const [],
    inputTokens: 0,
    outputTokens: 0,
    cacheReadTokens: 0,
    agentName: 'Coordinator',
    model: type == 'USER_INPUT' ? '' : 'claude-haiku-5-5',
    phase: AgentWorkflowPhase.contractDiscovery,
    vietnameseTitle: '',
    vietnameseDetail: '',
  );
}

void main() {
  final t0 = DateTime.utc(2026, 12, 22, 9);

  ConversationSession claudeSession() => ConversationSession(
    id: 'cid-plan-stop',
    title: 'Kế hoạch Claude',
    createdAt: t0,
    updatedAt: t0.add(const Duration(minutes: 2)),
    status: AgentStatus.completed,
    currentPhase: AgentWorkflowPhase.contractDiscovery,
    steps: [
      _step(0, 'USER_INPUT', t0),
      _step(1, 'PLANNER_RESPONSE', t0.add(const Duration(minutes: 1))),
    ],
    subagentLanes: const [],
    filesTouched: const [],
    commandsRun: const [],
    totalInputTokens: 0,
    totalOutputTokens: 0,
    totalCacheTokens: 0,
    source: 'claude-cli',
    pendingPlans: const [],
  );

  ChatTurnStreamState stoppedStream({PermissionRequest? permission}) =>
      ChatTurnStreamState(
        conversationId: 'cid-plan-stop',
        projectPath: '',
        userPrompt: '/plan lập kế hoạch',
        streamingText: '',
        isRunning: false,
        activeStepType: 'done',
        startedAt: t0,
        permissionRequest: permission,
      );

  PermissionRequest planRequest() => PermissionRequest(
    requestId: 'plan-stop-1',
    toolName: 'ExitPlanMode',
    input: const {'plan': '# Kế hoạch\n\n- Bước 1'},
    createdAt: t0,
  );

  Future<void> pumpCanvas(
    WidgetTester tester, {
    required ChatTurnStreamState? activeStream,
  }) async {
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
            session: claudeSession(),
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
            activeStream: activeStream,
            serverBaseUrl: 'http://fake-server:8787',
            pmPlansRepository: const _EmptyPlanRepo(),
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
            onAnswerPlan: (_, _, _) async => null,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  testWidgets('stream đã dừng nhưng còn yêu cầu duyệt kế hoạch thì vẫn hiện thẻ duyệt', (
    tester,
  ) async {
    await pumpCanvas(
      tester,
      activeStream: stoppedStream(permission: planRequest()),
    );
    expect(find.byType(PlanPermissionCard), findsOneWidget);
  });

  testWidgets('stream đã dừng và không còn yêu cầu duyệt thì không có thẻ duyệt', (
    tester,
  ) async {
    await pumpCanvas(tester, activeStream: stoppedStream());
    expect(find.byType(PlanPermissionCard), findsNothing);
  });
}

class _EmptyPlanRepo extends DelegationRepository {
  const _EmptyPlanRepo();

  @override
  Future<List<PmPlan>> fetchPlansForParent(
    String address, {
    required String parentConversationId,
  }) async => const [];
}
