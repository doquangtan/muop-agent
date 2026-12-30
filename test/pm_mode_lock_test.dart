import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/outgoing_message.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/pm_mode_chip.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/settings/domain/permission_mode_repository.dart';

const _desktop = Size(1400, 900);
const _mobile = Size(360, 640);

class _FakePermissionRepo implements PermissionModeRepository {
  @override
  Future<PermissionModeState?> fetch({
    required String address,
    required String provider,
  }) async => const PermissionModeState(fullAccess: false, editable: true);

  @override
  Future<String?> save({
    required String address,
    required String provider,
    required bool fullAccess,
  }) async => null;
}

class _FakePmRepo extends DelegationRepository {
  _FakePmRepo({this.pmStatus, this.plans = const []});

  PmModeStatus? pmStatus;
  List<PmPlan> plans;
  int fetchPmModeCalls = 0;
  int fetchPlansCalls = 0;
  Completer<void>? cancelGate;
  String? cancelError;
  final cancelledPlanIds = <String>[];

  @override
  Future<({PmPlan? plan, String? error})> cancelPlan(
    String address, {
    required String planId,
    String reason = '',
  }) async {
    cancelledPlanIds.add(planId);
    await cancelGate?.future;
    if (cancelError != null) return (plan: null, error: cancelError);
    pmStatus = _pmStatus(lock: null);
    plans = [_plan('cancelled', completed: 1)];
    return (plan: plans.first, error: null);
  }

  @override
  Future<PmModeStatus?> fetchPmMode(
    String address,
    String conversationId,
  ) async {
    fetchPmModeCalls++;
    return pmStatus;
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
  }) async => plans.isNotEmpty ? plans.first : null;
}

ConversationSession _session({AgentStatus status = AgentStatus.completed}) {
  final t0 = DateTime.utc(2026, 12, 23, 9);
  return ConversationSession(
    id: 'c1',
    title: 'PM Lock Test',
    createdAt: t0,
    updatedAt: t0,
    status: status,
    currentPhase: AgentWorkflowPhase.completed,
    steps: [
      AgentStep(
        stepIndex: 0,
        source: 'USER_EXPLICIT',
        type: 'USER_INPUT',
        status: 'DONE',
        createdAt: t0,
        content: 'Bắt đầu kế hoạch PM',
        thinking: '',
        toolCalls: const [],
        inputTokens: 0,
        outputTokens: 0,
        cacheReadTokens: 0,
        agentName: 'Coordinator',
        phase: AgentWorkflowPhase.completed,
        vietnameseTitle: '',
        vietnameseDetail: '',
      ),
      AgentStep(
        stepIndex: 1,
        source: 'MODEL',
        type: 'PLANNER_RESPONSE',
        status: 'DONE',
        createdAt: t0.add(const Duration(seconds: 2)),
        content: 'Đã lập kế hoạch PM.',
        thinking: '',
        toolCalls: const [],
        inputTokens: 0,
        outputTokens: 0,
        cacheReadTokens: 0,
        agentName: 'Coordinator',
        phase: AgentWorkflowPhase.completed,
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
    source: 'claude-cli',
  );
}

PmModeStatus _pmStatus({PmModeLock? lock}) => PmModeStatus(
  conversationId: 'c1',
  rootConversationId: 'c1',
  enabled: true,
  featureEnabled: true,
  configuredModelCount: 2,
  depth: 0,
  maxDepth: 2,
  usedSubagents: lock?.running ?? 0,
  maxSubagents: 6,
  remainingSubagents: 6 - (lock?.running ?? 0),
  runningSubagents: lock?.running ?? 0,
  maxConcurrentTotal: 2,
  lock: lock,
);

PmPlan _plan(String status, {int completed = 0, int running = 0}) {
  final t0 = DateTime.utc(2026, 12, 23, 9, 0, 1);
  return PmPlan(
    planId: 'plan-1',
    rootConversationId: 'c1',
    parentConversationId: 'c1',
    projectPath: '/tmp/proj',
    goal: 'Kế hoạch kiểm thử khóa composer',
    status: status,
    createdAt: t0.toIso8601String(),
    updatedAt: t0.toIso8601String(),
    tasks: [
      for (var i = 0; i < 4; i++)
        PmPlanTask(
          id: 'T${i + 1}',
          title: 'Việc ${i + 1}',
          role: 'worker',
          prompt: 'p',
          status: i < completed
              ? 'completed'
              : (i < completed + running ? 'running' : 'planned'),
        ),
    ],
  );
}

void _setSize(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

ThemeData _theme() => buildAppTheme(
  seedColor: const Color(0xFF4C8DFF),
  brightness: Brightness.dark,
);

void main() {
  test(
    'ChatSendResult và PmModeStatus giải mã pmLocked và lock từ JSON server',
    () {
      final sendRes = ChatSendResult.fromJson({
        'ok': false,
        'status': 'failed',
        'errorCode': 'pmLocked',
        'pmLocked': true,
        'error': 'Kế hoạch PM đang chạy (Hoàn thành 1/4).',
      }, httpStatus: 409);
      expect(sendRes.pmLocked, isTrue);
      expect(sendRes.errorCode, 'pmLocked');
      expect(sendRes.isDefinitiveFailure, isTrue);
      expect(sendRes.toJson()['pmLocked'], isTrue);

      final status = PmModeStatus.fromJson({
        'conversationId': 'c1',
        'rootConversationId': 'c1',
        'enabled': true,
        'featureEnabled': true,
        'configuredModelCount': 2,
        'depth': 0,
        'maxDepth': 2,
        'usedSubagents': 1,
        'maxSubagents': 6,
        'remainingSubagents': 5,
        'runningSubagents': 1,
        'maxConcurrentTotal': 2,
        'lock': {
          'planId': 'p1',
          'status': 'executing',
          'total': 4,
          'completed': 1,
          'running': 2,
        },
      });
      expect(status.lock, isNotNull);
      expect(status.lock!.planId, 'p1');
      expect(status.lock!.completed, 1);
      expect(status.lock!.total, 4);
      expect(status.lock!.running, 2);
    },
  );

  for (final size in [_desktop, _mobile]) {
    final tag = size == _mobile ? '360x640' : 'desktop';

    final cancelResult = ValueVariant({'thành công', 'hết thời gian chờ'});
    testWidgets(
      'Hủy trong thẻ PM chờ xác nhận, khóa nút và đối soát cả khi gặp lỗi ($tag)',
      (tester) async {
        _setSize(tester, size);
        final repo = _FakePmRepo(
          pmStatus: _pmStatus(
            lock: const PmModeLock(
              planId: 'plan-1',
              status: 'executing',
              total: 4,
              completed: 1,
              running: 2,
            ),
          ),
          plans: [_plan('executing', completed: 1, running: 2)],
        )..cancelGate = Completer<void>();
        final reconnect = StreamController<void>.broadcast();
        addTearDown(reconnect.close);

        await tester.pumpWidget(
          MaterialApp(
            theme: _theme(),
            home: Scaffold(
              body: ChatCanvasView(
                session: _session(),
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
                serverBaseUrl: 'http://localhost:8787',
                pmPlansRepository: repo,
                permissionModeRepository: _FakePermissionRepo(),
                connectEvents: reconnect.stream,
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
        await tester.pump(const Duration(milliseconds: 300));

        final button = find.byKey(const Key('pm-plan-cancel-btn'));
        final card = find.byKey(const ValueKey('pm-plan-banner-plan-1'));
        expect(find.descendant(of: card, matching: button), findsOneWidget);
        expect(find.byKey(const Key('composer-blocked-banner')), findsNothing);
        await tester.ensureVisible(button);
        await tester.pumpAndSettle();
        await tester.tap(button);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byKey(const Key('pm-cancel-plan-confirm')), findsOneWidget);
        expect(
          repo.cancelledPlanIds,
          isEmpty,
          reason: 'chưa xác nhận thì chưa hủy',
        );

        await tester.tap(
          find.byKey(const Key('pm-cancel-plan-confirm-button')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        // Phản hồi ngay: nhãn bận + nút bị khóa, chờ server xác nhận
        expect(find.text('Đang hủy…'), findsOneWidget);
        expect(tester.widget<TextButton>(button).onPressed, isNull);
        expect(repo.cancelledPlanIds, ['plan-1']);
        expect(find.byKey(const Key('composer-blocked')), findsNothing);

        final modeCalls = repo.fetchPmModeCalls;
        final planCalls = repo.fetchPlansCalls;
        if (cancelResult.currentValue == 'hết thời gian chờ') {
          repo.cancelError = 'Hết thời gian chờ hủy kế hoạch.';
        }
        repo.cancelGate!.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byKey(const Key('composer-blocked')), findsNothing);
        expect(repo.fetchPmModeCalls, greaterThan(modeCalls));
        expect(repo.fetchPlansCalls, greaterThan(planCalls));
        expect(find.text('Đang hủy…'), findsNothing);
        if (repo.cancelError != null) {
          expect(find.text(repo.cancelError!), findsOneWidget);
          expect(tester.widget<TextButton>(button).onPressed, isNotNull);
          expect(find.byKey(const Key('pm-plan-running')), findsOneWidget);
        } else {
          expect(button, findsNothing);
        }
        expect(tester.takeException(), isNull);
      },
      variant: cancelResult,
    );

    testWidgets(
      'plan đang chạy hiện trạng thái trong thẻ PM, vẫn nhắn được, chỉ khóa nút PM + model + mức suy nghĩ, tự mở khi plan kết thúc ($tag)',
      (tester) async {
        _setSize(tester, size);
        final repo = _FakePmRepo(
          pmStatus: _pmStatus(
            lock: const PmModeLock(
              planId: 'plan-1',
              status: 'executing',
              total: 4,
              completed: 1,
              running: 2,
            ),
          ),
          plans: [_plan('executing', completed: 1, running: 2)],
        );
        final reconnect = StreamController<void>.broadcast();
        addTearDown(reconnect.close);
        var sentCount = 0;

        await tester.pumpWidget(
          MaterialApp(
            theme: _theme(),
            home: Scaffold(
              body: ChatCanvasView(
                session: _session(),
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
                serverBaseUrl: 'http://localhost:8787',
                pmPlansRepository: repo,
                permissionModeRepository: _FakePermissionRepo(),
                connectEvents: reconnect.stream,
                onSelectProject: (_) {},
                onSelectAgent: (_) {},
                onSelectModel: (_) {},
                onStartNewConversation: () {},
                onSendMessage: (_, _) => sentCount++,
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
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.byKey(const Key('composer-blocked')), findsNothing);
        expect(
          find.descendant(
            of: find.byKey(const Key('chat-ai-card')),
            matching: find.byKey(const Key('pm-plan-running')),
          ),
          findsOneWidget,
        );
        expect(find.text('Kế hoạch PM đang chạy'), findsOneWidget);
        expect(find.text('Hoàn thành 1/4 · Đang thực thi 2'), findsOneWidget);
        expect(
          find.text('Đang khóa nút PM, model và mức suy nghĩ.'),
          findsOneWidget,
        );
        // Khung chat vẫn gõ và gửi được.
        final fieldOpen = tester.widget<TextField>(
          find.byKey(const Key('composer-text-field')),
        );
        expect(fieldOpen.enabled, isTrue);
        expect(fieldOpen.readOnly, isFalse);
        await tester.enterText(
          find.byKey(const Key('composer-text-field')),
          'nhắn khi PM đang chạy',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('composer-send-button')));
        await tester.pump();
        expect(sentCount, 1);
        // Chỉ khóa: nút bật/tắt PM và chọn model.
        final pmChipLock = tester.widget<IgnorePointer>(
          find
              .ancestor(
                of: find.byType(PmModeChip),
                matching: find.byType(IgnorePointer),
              )
              .first,
        );
        expect(pmChipLock.ignoring, isTrue);
        final modelButton = find.byKey(const Key('model-selector-button'));
        expect(modelButton, findsOneWidget);
        expect(
          tester.widget<PopupMenuButton<String>>(modelButton).enabled,
          isFalse,
        );
        // Nút duyệt/hủy/xem sơ đồ trong banner kế hoạch KHÔNG bị khóa bởi PM lock.
        expect(find.byKey(const Key('pm-plan-open-map')), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Plan kết thúc -> đối soát khi reconnect -> composer tự mở khóa.
        repo.pmStatus = _pmStatus(lock: null);
        repo.plans = [_plan('completed', completed: 4)];
        reconnect.add(null);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        expect(find.byKey(const Key('composer-blocked')), findsNothing);
        expect(find.byKey(const Key('pm-plan-running')), findsNothing);
        expect(
          tester.widget<PopupMenuButton<String>>(modelButton).enabled,
          isTrue,
        );
        final fieldUnlocked = tester.widget<TextField>(
          find.byKey(const Key('composer-text-field')),
        );
        expect(fieldUnlocked.enabled, isTrue);
        expect(fieldUnlocked.readOnly, isFalse);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'gửi bị server trả pmLocked=true: giữ lại nội dung đang soạn, báo lỗi tiếng Việt và đối soát pm-mode ($tag)',
      (tester) async {
        _setSize(tester, size);
        final repo = _FakePmRepo(pmStatus: _pmStatus(lock: null));
        final reconnect = StreamController<void>.broadcast();
        addTearDown(reconnect.close);

        List<OutgoingMessage> outgoing = const [];
        bool isSending = false;
        late StateSetter outerSetState;

        await tester.pumpWidget(
          MaterialApp(
            theme: _theme(),
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  outerSetState = setState;
                  return ChatCanvasView(
                    session: _session(),
                    outgoingMessages: outgoing,
                    projects: const <ProjectWorkspace>[],
                    selectedProject: null,
                    availableAgents: const ['Coordinator'],
                    availableModels: const ['claude-cli:claude-haiku-5-5-low'],
                    quotaScope: 'claude',
                    quotaReports: const {},
                    selectedAgent: 'Coordinator',
                    selectedModel: 'claude-cli:claude-haiku-5-5-low',
                    isNewConversationMode: false,
                    isSending: isSending,
                    activeStream: null,
                    serverBaseUrl: 'http://localhost:8787',
                    pmPlansRepository: repo,
                    permissionModeRepository: _FakePermissionRepo(),
                    connectEvents: reconnect.stream,
                    onSelectProject: (_) {},
                    onSelectAgent: (_) {},
                    onSelectModel: (_) {},
                    onStartNewConversation: () {},
                    onSendMessage: (text, images) {
                      outerSetState(() {
                        isSending = true;
                        outgoing = [
                          OutgoingMessage(
                            id: 'msg-lock-1',
                            text: text,
                            images: images,
                            targetKey: 'c1',
                            conversationId: 'c1',
                            projectPath: '',
                            model: 'claude-cli:claude-haiku-5-5-low',
                            agentName: 'Coordinator',
                            createdAt: DateTime.utc(2026, 12, 23, 9),
                          ),
                        ];
                      });
                    },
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
        await tester.pump(const Duration(milliseconds: 300));

        const draft = 'Hãy làm tiếp giúp tôi';
        await tester.enterText(
          find.byKey(const Key('composer-text-field')),
          draft,
        );
        await tester.tap(find.byKey(const Key('composer-send-button')));
        await tester.pump();

        final callsBefore = repo.fetchPmModeCalls;
        // Giả lập server trả pmLocked=true.
        repo.pmStatus = _pmStatus(
          lock: const PmModeLock(
            planId: 'plan-race',
            status: 'executing',
            total: 3,
            completed: 1,
            running: 1,
          ),
        );
        outerSetState(() {
          isSending = false;
          outgoing = [
            outgoing.first.copyWith(
              status: OutgoingStatus.failed,
              error:
                  'Kế hoạch PM đang chạy (Hoàn thành 1/3). '
                  'Khung chat bị khóa; dùng Đổi điều phối viên hoặc Hủy kế hoạch.',
            ),
          ];
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));

        // Nội dung đang soạn được khôi phục nguyên vẹn.
        final field = tester.widget<TextField>(
          find.byKey(const Key('composer-text-field')),
        );
        expect(field.controller?.text, draft);
        // Báo lỗi tiếng Việt & đối soát lại pm-mode, khung chat vẫn mở.
        expect(find.byType(SnackBar), findsOneWidget);
        expect(repo.fetchPmModeCalls, greaterThan(callsBefore));
        expect(find.byKey(const Key('composer-blocked')), findsNothing);
        expect(field.enabled, isTrue);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
