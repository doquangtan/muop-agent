import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/chat_chip.dart';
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
  }) async => plans;

  @override
  Future<PmPlan?> fetchLatestPlan(
    String address, {
    String? parentConversationId,
    String? planId,
  }) async => latest;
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

AgentStep _step(
  int index,
  String type,
  DateTime at, {
  String model = 'claude-haiku-5-5',
}) {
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

  Future<void> pumpCanvas(
    WidgetTester tester,
    DelegationRepository repo, {
    Size size = const Size(1400, 1000),
    ConversationSession? conversation,
    VoidCallback? onAgentMap,
  }) async {
    tester.view.physicalSize = size;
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
            session: conversation ?? session,
            onOpenTurnAgentMap: onAgentMap == null ? null : (_) => onAgentMap(),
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

  testWidgets(
    'Mobile đồng bộ chip người dùng, AI, tệp, Agent map và kế hoạch PM',
    (tester) async {
      var opened = false;
      await pumpCanvas(
        tester,
        _PlanRepo(plans: [_plan(status: 'completed')]),
        size: const Size(360, 800),
        onAgentMap: () => opened = true,
        conversation: session.copyWith(
          steps: [
            session.steps.first.copyWith(inputTokens: 87),
            session.steps[1].copyWith(
              model: '',
              inputTokens: 1234,
              outputTokens: 456,
            ),
          ],
          subagentLanes: [
            SubagentLane.fromJson({
              'id': 'sub',
              'spawned': true,
              'spawnStepIndex': 1,
            }),
          ],
          filesTouched: [
            FileTouchRecord.fromJson({
              'path': '/tmp/pm/main.dart',
              'action': 'EDIT',
              'stepIndex': 1,
            }),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final chips = find.byType(ChatChip);
      expect(chips, findsNWidgets(8));
      for (final label in [
        'In 87',
        'Out 0',
        '1 action',
        'Agent map · 1',
        'Sơ đồ phân rã · 3 việc',
        '1 tệp thay đổi',
        'In 1.2k',
        'Out 456',
      ]) {
        expect(
          find.descendant(of: chips, matching: find.text(label)),
          findsOneWidget,
        );
      }
      Set<double> heights() => {
        for (final chip in chips.evaluate()) chip.size!.height,
      };
      expect(heights(), {22.0});
      final labels = find.descendant(of: chips, matching: find.byType(Text));
      final icons = find.descendant(of: chips, matching: find.byType(Icon));
      expect(
        tester.widgetList<Text>(labels).map((t) => t.style?.fontSize).toSet(),
        {11.0},
      );
      expect(tester.widgetList<Icon>(icons).map((i) => i.size).toSet(), {13.0});
      expect(
        tester.getTopLeft(find.text('Out 456')).dy,
        greaterThan(tester.getTopLeft(find.text('1 action')).dy),
      );

      tester.platformDispatcher.textScaleFactorTestValue = 1.4;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpAndSettle();
      expect(heights(), hasLength(1));
      expect(heights().single, greaterThan(22.0));
      await tester.tap(find.text('Agent map · 1'));
      await tester.pumpAndSettle();
      expect(opened, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'chip Sơ đồ phân rã hiện ở lượt đã lập kế hoạch, kể cả kế hoạch đã xong',
    (tester) async {
      await pumpCanvas(tester, _PlanRepo(plans: [_plan(status: 'completed')]));
      expect(find.byKey(const Key('chat-turn-pm-plan-plan-1')), findsOneWidget);
      expect(find.text('Sơ đồ phân rã · 3 việc'), findsOneWidget);
    },
  );

  testWidgets(
    'kế hoạch đã từ chối không có chip; kế hoạch lập sau lượt cuối không gắn vào lượt đó',
    (tester) async {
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
      expect(
        find.byKey(const Key('chat-turn-pm-plan-plan-rejected')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('chat-turn-pm-plan-plan-late')),
        findsNothing,
      );
    },
  );

  testWidgets(
    'banner chỉ hiện khi kế hoạch đang chạy; xong thì ẩn và báo canvas tải lại',
    (tester) async {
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
    },
  );

  ToolCallInfo mcpCall(String tool, Object args) => ToolCallInfo(
    name: 'call_mcp_tool',
    args: {'ServerName': 'muop-agent', 'ToolName': tool, 'Arguments': args},
    summaryLabel: tool,
    repoTag: '',
  );

  testWidgets(
    'tool PM trong lượt tác động tới kế hoạch cũ: chip hiện ở đúng bong bóng đó',
    (tester) async {
      // Kế hoạch lập trước mọi lượt; lượt 2 (bước 2-3) gọi pm_add_task với planId của nó
      final touched = session.copyWith(
        steps: [
          session.steps[0],
          session.steps[1],
          session.steps[2],
          session.steps[3].copyWith(
            toolCalls: [
              mcpCall('pm_add_task', {'planId': 'plan-old', 'task': {}}),
            ],
          ),
        ],
      );
      await pumpCanvas(
        tester,
        _PlanRepo(
          plans: [
            _plan(
              status: 'executing',
              id: 'plan-old',
              createdAt: '2026-12-22T08:00:00.000Z',
            ),
          ],
        ),
        conversation: touched,
      );
      expect(
        find.byKey(const Key('chat-turn-pm-plan-plan-old')),
        findsOneWidget,
      );
      // Thẻ kế hoạch đang chạy nằm ở lượt gần nhất dùng tool MCP liên quan (lượt 2)
      expect(
        find.byKey(const ValueKey('pm-plan-banner-plan-old')),
        findsOneWidget,
      );
    },
  );

  ConversationSession withCalls(
    List<ToolCallInfo> turn1,
    List<ToolCallInfo> turn2,
  ) => session.copyWith(
    steps: [
      session.steps[0],
      session.steps[1].copyWith(toolCalls: turn1),
      session.steps[2],
      session.steps[3].copyWith(toolCalls: turn2),
    ],
  );

  /// Vị trí dọc của hai tin người dùng (lượt 1 rồi lượt 2), sắp từ trên xuống.
  List<double> userTops(WidgetTester tester) =>
      find
          .text('/plan lập kế hoạch')
          .evaluate()
          .map(
            (e) => tester.getTopLeft(find.byElementPredicate((x) => x == e)).dy,
          )
          .toList()
        ..sort();

  /// `top` của thẻ kế hoạch so với từng bong bóng lượt: thẻ nằm trong lượt nào thì `top` rơi vào lượt đó.
  Finder banner(String id) => find.byKey(ValueKey('pm-plan-banner-$id'));

  testWidgets(
    'agy sửa kế hoạch hai lượt liên tiếp, mỗi lượt có chip và chỉ lượt mới nhất có thẻ',
    (tester) async {
      final repo = _PlanRepo(plans: [_plan(status: 'pending_approval')]);
      final steps = [...session.steps.take(2)];
      for (var i = 1; i <= 2; i++) {
        steps.addAll([
          // agy có thể dùng lại stepIndex của lượt trước với thời gian mới.
          _step(2, 'USER_INPUT', t0.add(Duration(minutes: 2 * i))),
          _step(
            2 * i + 1,
            'PLANNER_RESPONSE',
            t0.add(Duration(minutes: 2 * i + 1)),
          ).copyWith(
            toolCalls: [
              mcpCall(
                'pm_edit_plan',
                '{"parentConversationId":"cid-chip","planId":"plan-1",'
                    '"tasks":[{"id":"T$i","model":"agy:gemini"}]}',
              ),
            ],
          ),
        ]);
        await pumpCanvas(
          tester,
          repo,
          size: const Size(1400, 1800),
          conversation: session.copyWith(steps: [...steps]),
        );
        final tops = userTops(tester);
        expect(tops, hasLength(i + 1));
        final chips = find.byKey(const Key('chat-turn-pm-plan-plan-1'));
        expect(chips, findsNWidgets(i + 1));
        final chipTops = [
          for (var j = 0; j <= i; j++) tester.getTopLeft(chips.at(j)).dy,
        ]..sort();
        for (var j = 0; j <= i; j++) {
          expect(chipTops[j], greaterThan(tops[j]));
          if (j < i) expect(chipTops[j], lessThan(tops[j + 1]));
        }
        expect(banner('plan-1'), findsOneWidget);
        expect(tester.getTopLeft(banner('plan-1')).dy, greaterThan(tops.last));
      }
    },
  );

  testWidgets(
    'thẻ kế hoạch ở lượt gần nhất dùng tool MCP liên quan, không lặp ở lượt cũ',
    (tester) async {
      // Lượt 1 lập kế hoạch (submit_plan), lượt 2 gọi pm_add_task cho đúng kế hoạch đó
      final convo = withCalls(
        [
          mcpCall('delegate_submit_plan', {'goal': 'g'}),
        ],
        [
          mcpCall('pm_add_task', {'planId': 'plan-1', 'task': {}}),
        ],
      );
      await pumpCanvas(
        tester,
        _PlanRepo(
          plans: [_plan(status: 'executing', id: 'plan-1')],
        ),
        conversation: convo,
      );
      expect(
        banner('plan-1'),
        findsOneWidget,
        reason: 'chỉ một thẻ, không lặp ở mọi lượt',
      );
      final bannerTop = tester.getTopLeft(banner('plan-1')).dy;
      final turn2Text = userTops(tester).last;
      // Danh sách đảo ngược: lượt 2 nằm dưới lượt 1; thẻ phải ở dưới tin người dùng của lượt 2
      expect(bannerTop, greaterThan(turn2Text));
    },
  );

  testWidgets(
    'tool đọc/nhận sự kiện (pm_next_event) của kế hoạch cũng đưa thẻ tới lượt đó',
    (tester) async {
      final convo = withCalls(
        [
          mcpCall('delegate_submit_plan', {'goal': 'g'}),
        ],
        [
          mcpCall('pm_next_event', {
            'parentConversationId': 'cid-chip',
            'afterSeq': 3,
          }),
        ],
      );
      await pumpCanvas(
        tester,
        _PlanRepo(
          plans: [_plan(status: 'executing', id: 'plan-1')],
        ),
        conversation: convo,
      );
      expect(banner('plan-1'), findsOneWidget);
      final bannerTop = tester.getTopLeft(banner('plan-1')).dy;
      final turn2Text = userTops(tester).last;
      expect(bannerTop, greaterThan(turn2Text));
    },
  );

  testWidgets(
    'lượt sau không dùng tool liên quan thì thẻ ở lại lượt lập kế hoạch',
    (tester) async {
      final convo = withCalls(
        [
          mcpCall('delegate_submit_plan', {'goal': 'g'}),
        ],
        [
          mcpCall('pm_add_task', {'planId': 'plan-khac', 'task': {}}),
        ],
      );
      await pumpCanvas(
        tester,
        _PlanRepo(
          plans: [_plan(status: 'executing', id: 'plan-1')],
        ),
        conversation: convo,
      );
      expect(banner('plan-1'), findsOneWidget);
      final bannerTop = tester.getTopLeft(banner('plan-1')).dy;
      final turn2Text = userTops(tester).last;
      expect(
        bannerTop,
        allOf(greaterThan(userTops(tester).first), lessThan(turn2Text)),
        reason: 'thẻ nằm ở lượt 1 (giữa tin người dùng lượt 1 và lượt 2)',
      );
    },
  );

  testWidgets(
    'lượt lập kế hoạch chưa tải vẫn có một nút hủy ở thẻ PM trong lượt AI mới nhất',
    (tester) async {
      await pumpCanvas(
        tester,
        _PlanRepo(
          plans: [
            _plan(
              status: 'executing',
              id: 'plan-old',
              createdAt: '2026-12-22T08:00:00.000Z',
            ),
          ],
        ),
      );
      final cancel = find.byKey(const Key('pm-plan-cancel-btn'));
      expect(cancel, findsOneWidget);
      expect(tester.getTopLeft(cancel).dy, greaterThan(userTops(tester).last));
      expect(find.byKey(const Key('composer-blocked-banner')), findsNothing);
      expect(find.byKey(const Key('chat-turn-pm-plan-plan-old')), findsNothing);
    },
  );

  testWidgets('tool PM chỉ đọc không làm hiện chip Sơ đồ phân rã', (
    tester,
  ) async {
    final readOnly = session.copyWith(
      steps: [
        session.steps[0],
        session.steps[1],
        session.steps[2],
        session.steps[3].copyWith(
          toolCalls: [
            mcpCall('delegate_plan_status', {'planId': 'plan-old'}),
          ],
        ),
      ],
    );
    await pumpCanvas(
      tester,
      _PlanRepo(
        plans: [
          _plan(
            status: 'executing',
            id: 'plan-old',
            createdAt: '2026-12-22T08:00:00.000Z',
          ),
        ],
      ),
      conversation: readOnly,
    );
    expect(find.byKey(const Key('chat-turn-pm-plan-plan-old')), findsNothing);
  });
}
