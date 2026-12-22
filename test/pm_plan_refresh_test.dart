import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Kế hoạch PM (Sơ đồ phân rã) phải hiện trong lượt đã lập kế hoạch, kể cả khi kế hoạch về sau
/// lượt đã xong, mà không cần thao tác nào khác (ví dụ bấm vào ô nhập).
///
/// Lỗi tái hiện: `_refreshPmPlans` chỉ chạy khi đổi session id hoặc `updatedAt`. Khi lượt chuyển từ
/// đang chạy sang đã xong mà `updatedAt` không đổi, danh sách kế hoạch không được tải lại.

/// Repo giả: trả về danh sách [plans] hiện tại, đếm số lần được gọi.
class _ScriptedPlanRepo extends DelegationRepository {
  _ScriptedPlanRepo();

  List<PmPlan> plans = const <PmPlan>[];
  int calls = 0;
  String? lastAddress;
  String? lastParentId;

  @override
  Future<List<PmPlan>> fetchPlansForParent(
    String address, {
    required String parentConversationId,
  }) async {
    calls++;
    lastAddress = address;
    lastParentId = parentConversationId;
    return plans;
  }
}

AgentStep _step(int index, String type, DateTime at) => AgentStep(
  stepIndex: index,
  source: type == 'USER_INPUT' ? 'USER_EXPLICIT' : 'MODEL',
  type: type,
  status: 'DONE',
  createdAt: at,
  content: type == 'USER_INPUT' ? 'Lập kế hoạch phân rã' : 'Đã lập kế hoạch.',
  thinking: '',
  toolCalls: const [],
  inputTokens: 0,
  outputTokens: 0,
  cacheReadTokens: 0,
  agentName: 'Coordinator',
  model: type == 'USER_INPUT' ? '' : 'agy:gemini-4-neon-high',
  phase: AgentWorkflowPhase.contractDiscovery,
  vietnameseTitle: '',
  vietnameseDetail: '',
);

final _t0 = DateTime.utc(2026, 12, 22, 9);
final _updatedAt = _t0.add(const Duration(minutes: 2));

ConversationSession _session({required AgentStatus status}) =>
    ConversationSession(
      id: 'cid-pm',
      title: 'Phân rã công việc',
      createdAt: _t0,
      updatedAt: _updatedAt,
      status: status,
      currentPhase: AgentWorkflowPhase.contractDiscovery,
      steps: [
        _step(0, 'USER_INPUT', _t0),
        _step(1, 'PLANNER_RESPONSE', _t0.add(const Duration(minutes: 1))),
      ],
      subagentLanes: const [],
      filesTouched: const [],
      commandsRun: const [],
      totalInputTokens: 0,
      totalOutputTokens: 0,
      totalCacheTokens: 0,
      source: 'agy',
      pendingPlans: const [],
    );

PmPlan _pendingPlan() => PmPlan(
  planId: 'plan-pm-1',
  rootConversationId: 'cid-pm',
  parentConversationId: 'cid-pm',
  projectPath: '/tmp/pm-demo',
  goal: 'Xây dựng TODO',
  status: 'pending_approval',
  tasks: const [],
  createdAt: _t0.add(const Duration(minutes: 1)).toIso8601String(),
);

void main() {
  Future<void> pumpCanvas(
    WidgetTester tester, {
    required ConversationSession session,
    required DelegationRepository repo,
    ChatTurnStreamState? activeStream,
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
            session: session,
            projects: const <ProjectWorkspace>[],
            selectedProject: null,
            availableAgents: const ['Coordinator'],
            availableModels: const ['agy:gemini-4-neon-high'],
            quotaScope: 'agy',
            quotaReports: const {},
            selectedAgent: 'Coordinator',
            selectedModel: 'agy:gemini-4-neon-high',
            isNewConversationMode: false,
            isSending: false,
            activeStream: activeStream,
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

  testWidgets(
    'lượt chuyển từ đang chạy sang đã xong (updatedAt không đổi) thì tải lại kế hoạch PM',
    (tester) async {
      final repo = _ScriptedPlanRepo();
      // Lượt đang chạy: chưa có kế hoạch
      await pumpCanvas(
        tester,
        session: _session(status: AgentStatus.running),
        repo: repo,
      );
      final callsWhileRunning = repo.calls;

      // Kế hoạch đã được lưu trên máy chủ; lượt xong, updatedAt giữ nguyên
      repo.plans = [_pendingPlan()];
      await pumpCanvas(
        tester,
        session: _session(status: AgentStatus.completed),
        repo: repo,
      );

      expect(
        repo.calls,
        greaterThan(callsWhileRunning),
        reason: 'Kế hoạch phải được tải lại khi lượt kết thúc',
      );
      expect(
        find.byKey(const ValueKey('pm-plan-banner-plan-pm-1')),
        findsOneWidget,
        reason: 'Banner Sơ đồ phân rã phải hiện ngay khi lượt đã xong',
      );
    },
  );

  testWidgets(
    'kế hoạch về sau lượt đã xong: hiện banner sau khi tải xong, không cần thao tác khác',
    (tester) async {
      final gate = Completer<List<PmPlan>>();
      // Lần tải đầu tiên trả chậm (mạng), kế hoạch đến sau khi lượt đã xong
      final slowRepo = _SlowPlanRepo(gate.future);
      await pumpCanvas(
        tester,
        session: _session(status: AgentStatus.completed),
        repo: slowRepo,
      );
      expect(find.byKey(const ValueKey('pm-plan-banner-plan-pm-1')), findsNothing);

      gate.complete([_pendingPlan()]);
      await tester.pump();
      await tester.pump();

      expect(
        find.byKey(const ValueKey('pm-plan-banner-plan-pm-1')),
        findsOneWidget,
        reason: 'Kết quả tải chậm phải được dựng lên màn hình ngay',
      );
    },
  );

  testWidgets('kế hoạch đã từ chối không hiện banner', (tester) async {
    final repo = _ScriptedPlanRepo()
      ..plans = [
        PmPlan(
          planId: 'plan-pm-1',
          rootConversationId: 'cid-pm',
          parentConversationId: 'cid-pm',
          projectPath: '/tmp/pm-demo',
          goal: 'Xây dựng TODO',
          status: 'rejected',
          tasks: const [],
          createdAt: _t0.add(const Duration(minutes: 1)).toIso8601String(),
        ),
      ];
    await pumpCanvas(
      tester,
      session: _session(status: AgentStatus.completed),
      repo: repo,
    );
    expect(find.byKey(const ValueKey('pm-plan-banner-plan-pm-1')), findsNothing);
  });

  testWidgets(
    'sự kiện PM nằm trong phần live text đúng thứ tự (trên banner kế hoạch) và ẩn khi live kết thúc',
    (tester) async {
      final repo = _ScriptedPlanRepo()
        ..plans = [
          PmPlan(
            planId: 'plan-pm-1',
            rootConversationId: 'cid-pm',
            parentConversationId: 'cid-pm',
            projectPath: '/tmp/pm-demo',
            goal: 'Xây dựng TODO',
            status: 'pending_approval',
            tasks: const [],
            createdAt: _t0.add(const Duration(seconds: 15)).toIso8601String(),
          ),
        ];
      final pmSteps = [
        _step(0, 'USER_INPUT', _t0),
        AgentStep(
          stepIndex: 1,
          source: 'MODEL',
          type: 'PLANNER_RESPONSE',
          status: 'DONE',
          createdAt: _t0.add(const Duration(seconds: 10)),
          content: 'Mở đầu lập kế hoạch.',
          thinking: '',
          toolCalls: const [],
          inputTokens: 0,
          outputTokens: 0,
          cacheReadTokens: 0,
          agentName: 'Coordinator',
          model: 'agy:gemini-4-neon-high',
          phase: AgentWorkflowPhase.contractDiscovery,
          vietnameseTitle: '',
          vietnameseDetail: '',
        ),
        AgentStep(
          stepIndex: 2,
          source: 'SYSTEM',
          type: 'PM_EVENT',
          status: 'DONE',
          createdAt: _t0.add(const Duration(seconds: 20)),
          content:
              '[{"seq":3605,"parentConversationId":"cid-pm","planId":"plan-pm-1","kind":"plan_approved","createdAt":"2026-12-22T09:00:20Z","payload":{}}]',
          thinking: '',
          toolCalls: const [],
          inputTokens: 0,
          outputTokens: 0,
          cacheReadTokens: 0,
          agentName: 'Coordinator',
          model: '',
          phase: AgentWorkflowPhase.contractDiscovery,
          vietnameseTitle: 'Sự kiện PM',
          vietnameseDetail: '',
        ),
        AgentStep(
          stepIndex: 3,
          source: 'MODEL',
          type: 'PLANNER_RESPONSE',
          status: 'DONE',
          createdAt: _t0.add(const Duration(seconds: 30)),
          content: 'Đã duyệt, đang theo dõi task.',
          thinking: '',
          toolCalls: const [],
          inputTokens: 0,
          outputTokens: 0,
          cacheReadTokens: 0,
          agentName: 'Coordinator',
          model: 'agy:gemini-4-neon-high',
          phase: AgentWorkflowPhase.contractDiscovery,
          vietnameseTitle: '',
          vietnameseDetail: '',
        ),
        AgentStep(
          stepIndex: 4,
          source: 'SYSTEM',
          type: 'PM_EVENT',
          status: 'DONE',
          createdAt: _t0.add(const Duration(seconds: 40)),
          content:
              '[{"seq":4519,"parentConversationId":"cid-pm","planId":"plan-pm-1","kind":"task_completed","createdAt":"2026-12-22T09:00:40Z","payload":{"planTaskId":"T8b","model":"claude-sonnet-5-5-high","filesModified":[]}}]',
          thinking: '',
          toolCalls: const [],
          inputTokens: 0,
          outputTokens: 0,
          cacheReadTokens: 0,
          agentName: 'Coordinator',
          model: '',
          phase: AgentWorkflowPhase.contractDiscovery,
          vietnameseTitle: 'Sự kiện PM',
          vietnameseDetail: '',
        ),
      ];
      final liveSession = ConversationSession(
        id: 'cid-pm',
        title: 'Phân rã công việc',
        createdAt: _t0,
        updatedAt: _updatedAt,
        status: AgentStatus.running,
        currentPhase: AgentWorkflowPhase.contractDiscovery,
        steps: pmSteps,
        subagentLanes: const [],
        filesTouched: const [],
        commandsRun: const [],
        totalInputTokens: 0,
        totalOutputTokens: 0,
        totalCacheTokens: 0,
        source: 'agy',
        pendingPlans: const [],
      );
      final liveStream = ChatTurnStreamState(
        conversationId: 'cid-pm',
        projectPath: '/tmp/pm-demo',
        userPrompt: 'Lập kế hoạch phân rã',
        streamingText: 'Mọi task xong, giờ tôi tự kiểm chứng.',
        isRunning: true,
        activeStepType: 'text',
        startedAt: _t0,
      );

      await pumpCanvas(
        tester,
        session: liveSession,
        repo: repo,
        activeStream: liveStream,
      );

      final yText1 = tester.getTopLeft(find.text('Mở đầu lập kế hoạch.')).dy;
      final yEv1 = tester
          .getTopLeft(find.byKey(const ValueKey('pm-event-step-2')))
          .dy;
      final yText2 = tester
          .getTopLeft(find.text('Đã duyệt, đang theo dõi task.'))
          .dy;
      final yEv2 = tester
          .getTopLeft(find.byKey(const ValueKey('pm-event-step-4')))
          .dy;
      final yLive = tester
          .getTopLeft(find.text('Mọi task xong, giờ tôi tự kiểm chứng.'))
          .dy;
      final yBanner = tester
          .getTopLeft(find.byKey(const ValueKey('pm-plan-banner-plan-pm-1')))
          .dy;

      expect(yText1, lessThan(yEv1));
      expect(yEv1, lessThan(yText2));
      expect(yText2, lessThan(yEv2));
      expect(yEv2, lessThan(yLive));
      expect(yLive, lessThan(yBanner));

      // Khi live text kết thúc: không còn hiện các dòng sự kiện PM nữa
      final doneSession = ConversationSession(
        id: 'cid-pm',
        title: 'Phân rã công việc',
        createdAt: _t0,
        updatedAt: _updatedAt,
        status: AgentStatus.completed,
        currentPhase: AgentWorkflowPhase.contractDiscovery,
        steps: [
          ...pmSteps,
          AgentStep(
            stepIndex: 5,
            source: 'MODEL',
            type: 'PLANNER_RESPONSE',
            status: 'DONE',
            createdAt: _t0.add(const Duration(seconds: 50)),
            content: 'Đã hoàn tất toàn bộ kế hoạch.',
            thinking: '',
            toolCalls: const [],
            inputTokens: 0,
            outputTokens: 0,
            cacheReadTokens: 0,
            agentName: 'Coordinator',
            model: 'agy:gemini-4-neon-high',
            phase: AgentWorkflowPhase.contractDiscovery,
            vietnameseTitle: '',
            vietnameseDetail: '',
          ),
        ],
        subagentLanes: const [],
        filesTouched: const [],
        commandsRun: const [],
        totalInputTokens: 0,
        totalOutputTokens: 0,
        totalCacheTokens: 0,
        source: 'agy',
        pendingPlans: const [],
      );
      await pumpCanvas(
        tester,
        session: doneSession,
        repo: repo,
        activeStream: null,
      );

      expect(find.byKey(const ValueKey('pm-event-step-2')), findsNothing);
      expect(find.byKey(const ValueKey('pm-event-step-4')), findsNothing);
      expect(find.text('Đã hoàn tất toàn bộ kế hoạch.'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}

/// Repo giả trả về kết quả của một Future cho lần gọi đầu tiên.
class _SlowPlanRepo extends DelegationRepository {
  _SlowPlanRepo(this._future);

  final Future<List<PmPlan>> _future;

  @override
  Future<List<PmPlan>> fetchPlansForParent(
    String address, {
    required String parentConversationId,
  }) => _future;
}
