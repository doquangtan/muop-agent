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
import 'package:muop_agent/features/settings/domain/permission_mode_repository.dart';

class _CountingPermissionRepo implements PermissionModeRepository {
  int fetchCalls = 0;

  @override
  Future<PermissionModeState?> fetch({
    required String address,
    required String provider,
  }) async {
    fetchCalls++;
    return const PermissionModeState(fullAccess: false, editable: true);
  }

  @override
  Future<String?> save({
    required String address,
    required String provider,
    required bool fullAccess,
  }) async => null;
}

class _CountingDelegationRepo extends DelegationRepository {
  _CountingDelegationRepo({this.plans = const []});

  final List<PmPlan> plans;
  int fetchPmModeCalls = 0;
  int fetchPlansCalls = 0;
  int fetchLatestPlanCalls = 0;

  @override
  Future<PmModeStatus?> fetchPmMode(
    String address,
    String conversationId,
  ) async {
    fetchPmModeCalls++;
    return const PmModeStatus(
      conversationId: 'cid-page-test',
      rootConversationId: 'cid-page-test',
      enabled: true,
      featureEnabled: true,
      configuredModelCount: 2,
      depth: 0,
      maxDepth: 2,
      usedSubagents: 1,
      maxSubagents: 4,
      remainingSubagents: 3,
      runningSubagents: 0,
      maxConcurrentTotal: 4,
    );
  }

  @override
  Future<List<PmPlan>> fetchPlansForParent(
    String address, {
    required String parentConversationId,
  }) async {
    fetchPlansCalls++;
    return plans;
  }

  @override
  Future<PmPlan?> fetchLatestPlan(
    String address, {
    String? parentConversationId,
    String? planId,
  }) async {
    fetchLatestPlanCalls++;
    return plans.isNotEmpty ? plans.first : null;
  }
}

AgentStep _step(int index, String type, DateTime at, String content) {
  return AgentStep(
    stepIndex: index,
    source: type == 'USER_INPUT' ? 'USER_EXPLICIT' : 'MODEL',
    type: type,
    status: 'DONE',
    createdAt: at,
    content: content,
    thinking: '',
    toolCalls: const [],
    inputTokens: 0,
    outputTokens: 0,
    cacheReadTokens: 0,
    agentName: 'Coordinator',
    phase: AgentWorkflowPhase.completed,
    vietnameseTitle: '',
    vietnameseDetail: '',
  );
}

ConversationSession _session({
  required List<AgentStep> steps,
  required DateTime updatedAt,
}) {
  return ConversationSession(
    id: 'cid-page-test',
    title: 'Pagination Side Load Test',
    createdAt: DateTime.utc(2026, 12, 23, 8),
    updatedAt: updatedAt,
    status: AgentStatus.completed,
    currentPhase: AgentWorkflowPhase.completed,
    steps: steps,
    subagentLanes: const [],
    filesTouched: const [],
    commandsRun: const [],
    totalInputTokens: 0,
    totalOutputTokens: 0,
    totalCacheTokens: 0,
    source: 'claude-cli',
  );
}

PmPlan _activePlan(DateTime at) {
  return PmPlan(
    planId: 'plan-active-1',
    rootConversationId: 'cid-page-test',
    parentConversationId: 'cid-page-test',
    projectPath: '/tmp/proj',
    goal: 'Kế hoạch đang chạy',
    status: 'executing',
    createdAt: at.toIso8601String(),
    updatedAt: at.toIso8601String(),
    tasks: const [
      PmPlanTask(
        id: 'T1',
        title: 'Task 1',
        role: 'dev',
        prompt: 'p',
        status: 'running',
      ),
    ],
  );
}

void main() {
  testWidgets(
    'quyền tool, PM mode và kế hoạch PM không tải lại khi load trang cũ/khóa đồng bộ, chỉ tải ở trang đầu và khi reconnect',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final t0 = DateTime.utc(2026, 12, 23, 9);
      final permRepo = _CountingPermissionRepo();
      final delRepo = _CountingDelegationRepo(
        plans: [_activePlan(t0.add(const Duration(seconds: 2)))],
      );
      final reconnect = StreamController<void>.broadcast();
      addTearDown(reconnect.close);

      var loadedOlder = false;
      var currentSession = _session(
        steps: [
          _step(2, 'USER_INPUT', t0, 'Hỏi hiện tại'),
          _step(3, 'PLANNER_RESPONSE', t0.add(const Duration(seconds: 5)), 'Đáp hiện tại'),
        ],
        updatedAt: t0.add(const Duration(seconds: 30)),
      );
      String? syncBlockedReason;
      late StateSetter outerSetState;

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: const Color(0xFF4C8DFF),
            brightness: Brightness.dark,
          ),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                outerSetState = setState;
                return ChatCanvasView(
                  session: currentSession,
                  projects: const <ProjectWorkspace>[],
                  selectedProject: null,
                  availableAgents: const ['Coordinator'],
                  availableModels: const ['claude-cli:claude-haiku-5-5-low'],
                  quotaScope: 'claude',
                  quotaReports: const {},
                  selectedAgent: 'Coordinator',
                  selectedModel: 'claude-cli:claude-haiku-5-5-low',
                  isNewConversationMode: false,
                  isSending: false,
                  activeStream: null,
                  syncBlockedReason: syncBlockedReason,
                  serverBaseUrl: 'http://fake-server:8787',
                  permissionModeRepository: permRepo,
                  pmPlansRepository: delRepo,
                  connectEvents: reconnect.stream,
                  onLoadOlderHistory: () async {
                    if (loadedOlder) return false;
                    loadedOlder = true;
                    outerSetState(() {
                      syncBlockedReason = 'Đang tải lịch sử cũ…';
                    });
                    await Future<void>.delayed(Duration.zero);
                    outerSetState(() {
                      currentSession = _session(
                        steps: [
                          _step(
                            0,
                            'USER_INPUT',
                            t0.subtract(const Duration(minutes: 2)),
                            'Hỏi cũ hơn',
                          ),
                          _step(
                            1,
                            'PLANNER_RESPONSE',
                            t0.subtract(const Duration(minutes: 1)),
                            'Đáp cũ hơn',
                          ),
                          ...currentSession.steps,
                        ],
                        updatedAt: t0.add(const Duration(minutes: 1)),
                      );
                      syncBlockedReason = null;
                    });
                    return false;
                  },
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
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Trang đầu: mỗi API tải đúng 1 lần; banner dùng initialPlan nên không gọi fetchLatestPlan thừa.
      expect(permRepo.fetchCalls, 1);
      expect(delRepo.fetchPmModeCalls, 1);
      expect(delRepo.fetchPlansCalls, 1);
      expect(delRepo.fetchLatestPlanCalls, 0);
      expect(find.byType(PmPlanBannerCard), findsOneWidget);

      // Chu kỳ khóa/mở khóa đồng bộ thêm (ví dụ tải trang tiếp theo) cũng không được remount hay reload API phụ.
      outerSetState(() => syncBlockedReason = 'Đang tải lịch sử cũ…');
      await tester.pump();
      outerSetState(() {
        currentSession = _session(
          steps: currentSession.steps,
          updatedAt: t0.add(const Duration(minutes: 2)),
        );
        syncBlockedReason = null;
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('Hỏi cũ hơn'), findsOneWidget);
      expect(permRepo.fetchCalls, 1);
      expect(delRepo.fetchPmModeCalls, 1);
      expect(delRepo.fetchPlansCalls, 1);
      expect(delRepo.fetchLatestPlanCalls, 0);

      // Khi socket reconnect -> toàn bộ các mục phụ tải lại đúng 1 lần để đối soát trạng thái mới.
      reconnect.add(null);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(permRepo.fetchCalls, 2);
      expect(delRepo.fetchPmModeCalls, 2);
      expect(delRepo.fetchPlansCalls, 2);
      expect(delRepo.fetchLatestPlanCalls, 1);
    },
  );
}
