import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_banner_card.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Kế hoạch PM: banner trên thanh ghim chỉ hiện khi còn đang chạy; khi xong, chip "Sơ đồ phân rã" nằm
/// ở lượt đã lập kế hoạch (cùng hàng với Agent map).
class _PlanRepo extends DelegationRepository {
  _PlanRepo({this.plans = const [], this.latest});

  final List<PmPlan> plans;
  final PmPlan? latest;

  @override
  Future<List<PmPlan>> fetchPlansForParent(
    String address, {
    required String parentConversationId,
  }) async =>
      plans;

  @override
  Future<PmPlan?> fetchLatestPlan(
    String address, {
    String? parentConversationId,
    String? planId,
  }) async =>
      latest;
}

PmPlan _plan({
  required String status,
  String id = 'plan-1',
  String createdAt = '2026-12-22T09:00:30.000Z',
  int tasks = 3,
}) {
  return PmPlan(
    planId: id,
    rootConversationId: 'cid-chip',
    parentConversationId: 'cid-chip',
    projectPath: '/tmp/pm',
    goal: 'Mục tiêu thử',
    status: status,
    createdAt: createdAt,
    tasks: [
      for (var i = 1; i <= tasks; i++)
        PmPlanTask(
          id: 'T$i',
          title: 'Việc $i',
          role: 'dev',
          prompt: 'p',
          status: 'completed',
        ),
    ],
  );
}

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
  final session = ConversationSession(
    id: 'cid-chip',
    title: 'Chip PM',
    createdAt: t0,
    updatedAt: t0.add(const Duration(minutes: 2)),
    status: AgentStatus.completed,
    currentPhase: AgentWorkflowPhase.contractDiscovery,
    steps: [
      _step(0, 'USER_INPUT', t0),
      _step(1, 'PLANNER_RESPONSE', t0.add(const Duration(minutes: 1))),
      // Lượt sau: người dùng duyệt kế hoạch và gửi tin tiếp theo
      _step(2, 'USER_INPUT', t0.add(const Duration(minutes: 3))),
      _step(3, 'PLANNER_RESPONSE', t0.add(const Duration(minutes: 4))),
    ],
    subagentLanes: const [],
    filesTouched: const [],
    commandsRun: const [],
    totalInputTokens: 0,
    totalOutputTokens: 0,
    totalCacheTokens: 0,
    source: 'claude-cli',
  );

  Future<void> pumpCanvas(WidgetTester tester, DelegationRepository repo) async {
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
            activeStream: null,
            serverBaseUrl: 'http://fake-server:8787',
            pmPlansRepository: repo,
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

  testWidgets('chip Sơ đồ phân rã hiện ở lượt đã lập kế hoạch, kể cả kế hoạch đã xong', (
    tester,
  ) async {
    await pumpCanvas(
      tester,
      _PlanRepo(plans: [_plan(status: 'completed')]),
    );
    expect(find.byKey(const Key('chat-turn-pm-plan-plan-1')), findsOneWidget);
    expect(find.text('Sơ đồ phân rã · 3 việc'), findsOneWidget);
  });

  testWidgets('kế hoạch đã từ chối không có chip; kế hoạch lập sau lượt cuối không gắn vào lượt đó', (
    tester,
  ) async {
    await pumpCanvas(
      tester,
      _PlanRepo(
        plans: [
          _plan(status: 'rejected', id: 'plan-rejected'),
          _plan(
            status: 'completed',
            id: 'plan-late',
            createdAt: '2026-12-22T09:10:00.000Z',
          ),
        ],
      ),
    );
    expect(find.byKey(const Key('chat-turn-pm-plan-plan-rejected')), findsNothing);
    expect(find.byKey(const Key('chat-turn-pm-plan-plan-late')), findsNothing);
  });

  testWidgets('banner chỉ hiện khi kế hoạch đang chạy; xong thì ẩn và báo canvas tải lại', (
    tester,
  ) async {
    final events = StreamController<dynamic>.broadcast();
    addTearDown(events.close);
    var changed = 0;
    final running = _plan(status: 'executing');
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: PmPlanBannerCard(
            serverAddress: 'http://fake-server:8787',
            conversationId: 'cid-chip',
            repository: _PlanRepo(latest: running),
            planStream: events.stream,
            onChanged: () => changed++,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('pm-plan-open-map')), findsOneWidget);

    events.add({
      'rootConversationId': 'cid-chip',
      'plan': {
        'planId': 'plan-1',
        'rootConversationId': 'cid-chip',
        'parentConversationId': 'cid-chip',
        'projectPath': '/tmp/pm',
        'goal': 'Mục tiêu thử',
        'status': 'completed',
        'tasks': const [],
      },
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const Key('pm-plan-open-map')), findsNothing);
    expect(changed, 1, reason: 'canvas phải được báo để tải lại chip');
  });
}
