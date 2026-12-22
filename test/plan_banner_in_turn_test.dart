import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/interactions/domain/interaction_entities.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Kế hoạch PM: banner trên thanh ghim chỉ hiện khi còn đang chạy; khi xong, chip "Sơ đồ phân rã" nằm
/// ở lượt đã lập kế hoạch (cùng hàng với Agent map).
AgentStep _step(int index, String type, DateTime at, {String model = 'claude-haiku-5-5'}) {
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
    model: type == 'USER_INPUT' ? '' : model,
    phase: AgentWorkflowPhase.contractDiscovery,
    vietnameseTitle: '',
    vietnameseDetail: '',
  );
}

void main() {
  final t0 = DateTime.utc(2026, 12, 22, 9);
  PlanArtifactInfo agyPlan() => const PlanArtifactInfo(
        fileName: 'implementation_plan.md',
        filePath: '/tmp/brain/implementation_plan.md',
        title: 'Kế hoạch thử',
        summary: 'Tóm tắt',
        updatedAt: '2026-12-22T09:01:00Z',
        requestFeedback: true,
        content: '# Kế hoạch thử',
      );

  ConversationSession sessionWith({List<PlanArtifactInfo> plans = const []}) =>
      ConversationSession(
        id: 'cid-chip',
        title: 'Banner trong lượt',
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
        source: 'agy',
        pendingPlans: plans,
      );

  Future<void> pumpCanvas(WidgetTester tester, ConversationSession session) async {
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
            availableModels: const ['agy:gemini-test'],
            quotaScope: 'agy',
            quotaReports: const {},
            selectedAgent: 'Coordinator',
            selectedModel: 'agy:gemini-test',
            isNewConversationMode: false,
            isSending: false,
            activeStream: null,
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
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  testWidgets('banner plan agy chờ duyệt nằm trong bong bóng lượt AI, dưới nội dung trả lời', (
    tester,
  ) async {
    await pumpCanvas(tester, sessionWith(plans: [agyPlan()]));
    final banner = find.byKey(const ValueKey('agy-plan-banner-implementation_plan.md'));
    expect(banner, findsOneWidget);
    final response = find.text('Đã lập kế hoạch.');
    expect(response, findsOneWidget);
    // Nằm dưới nội dung trả lời của lượt, không nằm ở thanh ghim phía trên
    expect(
      tester.getTopLeft(banner).dy,
      greaterThan(tester.getTopLeft(response).dy),
    );
  });

  testWidgets('không có kế hoạch chờ thì không có banner trong lượt', (tester) async {
    await pumpCanvas(tester, sessionWith());
    expect(
      find.byKey(const ValueKey('agy-plan-banner-implementation_plan.md')),
      findsNothing,
    );
  });
}

class _EmptyPlanRepo extends DelegationRepository {
  const _EmptyPlanRepo();

  @override
  Future<List<PmPlan>> fetchPlansForParent(
    String address, {
    required String parentConversationId,
  }) async =>
      const [];
}
