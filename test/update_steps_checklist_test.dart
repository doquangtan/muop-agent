import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/checklist_steps.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

AgentStep _step({
  required int index,
  required String type,
  required String content,
  List<ToolCallInfo> tools = const [],
  String status = 'DONE',
}) {
  return AgentStep(
    stepIndex: index,
    source: type == 'USER_INPUT' ? 'USER_EXPLICIT' : 'MODEL',
    type: type,
    status: status,
    createdAt: DateTime(2026, 12, 11, 2, 0, index),
    content: content,
    thinking: '',
    toolCalls: tools,
    inputTokens: 0,
    outputTokens: 0,
    cacheReadTokens: 0,
    agentName: 'Coordinator',
    phase: AgentWorkflowPhase.contractDiscovery,
    vietnameseTitle: 'Trả lời',
    vietnameseDetail: '',
  );
}

ToolCallInfo _updateStepsTool(String stepsJson) {
  return ToolCallInfo(
    name: 'update_steps',
    args: {'steps': stepsJson},
    summaryLabel: 'Cập nhật checklist',
    repoTag: 'muop-agent',
  );
}

ConversationSession _session(
  List<AgentStep> steps, {
  AgentStatus status = AgentStatus.completed,
}) {
  return ConversationSession(
    id: 'cid-update-steps',
    title: 'Test checklist update_steps',
    createdAt: DateTime(2026, 12, 11, 1),
    updatedAt: DateTime(2026, 12, 11, 2, 0, steps.length),
    status: status,
    currentPhase: AgentWorkflowPhase.parallelExecution,
    steps: steps,
    subagentLanes: const [],
    filesTouched: const [],
    commandsRun: const [],
    totalInputTokens: 0,
    totalOutputTokens: 0,
    totalCacheTokens: 0,
    source: 'agy',
  );
}

Future<void> _pumpCanvas(
  WidgetTester tester,
  ConversationSession session, {
  bool disableAnimations = false,
}) async {
  tester.view.physicalSize = const Size(1400, 1000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    MediaQuery(
      data: MediaQueryData(
        size: const Size(1400, 1000),
        disableAnimations: disableAnimations,
      ),
      child: MaterialApp(
        theme: buildAppTheme(
          seedColor: kDefaultThemeSeed,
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
    ),
  );
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  group('checklist_steps domain', () {
    test('parseUpdateSteps đọc đủ 5 trạng thái từ chuỗi JSON và mảng', () {
      const jsonStr =
          '[{"status":"done","title":"Bước 1"},'
          '{"status":"in_progress","title":"Bước 2"},'
          '{"status":"pending","title":"Bước 3"},'
          '{"status":"skipped","title":"Bước 4"},'
          '{"status":"failed","title":"Bước 5"}]';
      final fromStr = parseUpdateSteps({'steps': jsonStr});
      expect(fromStr, isNotNull);
      expect(fromStr!.length, 5);
      expect(fromStr[0].status, ChecklistStepStatus.done);
      expect(fromStr[1].status, ChecklistStepStatus.inProgress);
      expect(fromStr[2].status, ChecklistStepStatus.pending);
      expect(fromStr[3].status, ChecklistStepStatus.skipped);
      expect(fromStr[4].status, ChecklistStepStatus.failed);

      final fromList = parseUpdateSteps({
        'steps': [
          {'status': 'done', 'title': 'A'},
        ],
      });
      expect(fromList?.single.title, 'A');
      expect(fromList?.single.isDone, isTrue);
    });

    test('extractLatestChecklistSteps luôn lấy update_steps mới nhất trong lượt', () {
      final steps = [
        _step(
          index: 1,
          type: 'PLANNER_RESPONSE',
          content: '',
          tools: [
            _updateStepsTool(
              '[{"status":"in_progress","title":"Đọc code"},{"status":"pending","title":"Sửa lỗi"}]',
            ),
          ],
        ),
        _step(
          index: 2,
          type: 'PLANNER_RESPONSE',
          content: 'Đã sửa xong',
          tools: [
            _updateStepsTool(
              '[{"status":"done","title":"Đọc code"},{"status":"in_progress","title":"Sửa lỗi"}]',
            ),
          ],
        ),
      ];
      final latest = extractLatestChecklistSteps(steps);
      expect(latest.length, 2);
      expect(latest[0].status, ChecklistStepStatus.done);
      expect(latest[1].status, ChecklistStepStatus.inProgress);
    });
  });

  group('ChatCanvasView update_steps checklist card', () {
    testWidgets('hiển thị checklist mới nhất trong phản hồi đang chạy và cập nhật khi có step mới', (
      tester,
    ) async {
      final userStep = _step(index: 0, type: 'USER_INPUT', content: 'Sửa lỗi BSON');
      final step1 = _step(
        index: 1,
        type: 'PLANNER_RESPONSE',
        content: '',
        tools: [
          _updateStepsTool(
            '[{"status":"in_progress","title":"Khảo sát BSON"},{"status":"pending","title":"Viết unit test"}]',
          ),
        ],
      );

      await _pumpCanvas(
        tester,
        _session([userStep, step1], status: AgentStatus.running),
      );

      expect(find.byKey(const ValueKey('chat-turn-checklist-0')), findsOneWidget);
      expect(find.text('Khảo sát BSON'), findsOneWidget);
      expect(find.text('Viết unit test'), findsOneWidget);
      expect(find.text('0/2 • 1 đang làm'), findsOneWidget);
      expect(find.text('Đang làm'), findsOneWidget);

      // AI cập nhật bước mới trong cùng lượt phản hồi
      final step2 = _step(
        index: 2,
        type: 'PLANNER_RESPONSE',
        content: 'Đã kiểm tra xong, bắt đầu viết test.',
        tools: [
          _updateStepsTool(
            '[{"status":"done","title":"Khảo sát BSON"},{"status":"in_progress","title":"Viết unit test"}]',
          ),
        ],
      );

      await _pumpCanvas(
        tester,
        _session([userStep, step1, step2], status: AgentStatus.running),
      );

      expect(find.text('1/2 • 1 đang làm'), findsOneWidget);
      expect(find.text('Đang làm'), findsOneWidget);

      // AI hoàn tất toàn bộ checklist
      final step3 = _step(
        index: 3,
        type: 'PLANNER_RESPONSE',
        content: 'Đã xong toàn bộ.',
        tools: [
          _updateStepsTool(
            '[{"status":"done","title":"Khảo sát BSON"},{"status":"done","title":"Viết unit test"}]',
          ),
        ],
      );

      await _pumpCanvas(
        tester,
        _session([userStep, step1, step2, step3], status: AgentStatus.completed),
      );

      expect(find.text('2/2 xong'), findsOneWidget);
      expect(find.text('Đang làm'), findsNothing);
    });

    testWidgets('lượt không có update_steps không vẽ checklist; hai lượt riêng biệt giữ checklist riêng', (
      tester,
    ) async {
      final session = _session([
        _step(index: 0, type: 'USER_INPUT', content: 'Hỏi nhanh'),
        _step(index: 1, type: 'PLANNER_RESPONSE', content: 'Trả lời không có checklist'),
        _step(index: 2, type: 'USER_INPUT', content: 'Làm tác vụ có checklist'),
        _step(
          index: 3,
          type: 'PLANNER_RESPONSE',
          content: 'Đã hoàn thành',
          tools: [
            _updateStepsTool(
              '[{"status":"done","title":"Bước A"},{"status":"skipped","title":"Bước B"}]',
            ),
          ],
        ),
      ]);

      await _pumpCanvas(tester, session, disableAnimations: true);

      expect(find.byKey(const ValueKey('chat-turn-checklist-0')), findsNothing);
      expect(find.byKey(const ValueKey('chat-turn-checklist-2')), findsOneWidget);
      expect(find.text('Bước A'), findsOneWidget);
      expect(find.text('Bước B'), findsOneWidget);
      expect(find.text('Bỏ qua'), findsOneWidget);
      expect(find.text('1/2 xong'), findsOneWidget);

      // Bấm thu gọn header sẽ ẩn danh sách bước
      await tester.tap(find.text('Các bước thực hiện'));
      await tester.pump();
      expect(find.text('Bước A'), findsNothing);

      // Bấm lại sẽ mở ra
      await tester.tap(find.text('Các bước thực hiện'));
      await tester.pump();
      expect(find.text('Bước A'), findsOneWidget);
    });

    testWidgets('hỗ trợ TodoWrite của claude-cli và hiện activeForm khi đang làm', (
      tester,
    ) async {
      final session = ConversationSession(
        id: 'cid-claude-todo',
        title: 'Test Claude TodoWrite',
        createdAt: DateTime(2026, 12, 11, 1),
        updatedAt: DateTime(2026, 12, 11, 2, 0, 2),
        status: AgentStatus.running,
        currentPhase: AgentWorkflowPhase.parallelExecution,
        steps: [
          _step(index: 0, type: 'USER_INPUT', content: 'Kiểm tra API'),
          _step(
            index: 1,
            type: 'PLANNER_RESPONSE',
            content: 'Đang kiểm tra các module.',
            tools: const [
              ToolCallInfo(
                name: 'TodoWrite',
                args: {
                  'todos': [
                    {
                      'content': 'Đọc router',
                      'activeForm': 'Đang đọc router',
                      'status': 'completed',
                    },
                    {
                      'content': 'Chạy unit test',
                      'activeForm': 'Đang chạy unit test',
                      'status': 'in_progress',
                    },
                  ],
                },
                summaryLabel: 'Cập nhật checklist (1/2)',
                repoTag: 'muop-agent',
              ),
            ],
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

      await _pumpCanvas(tester, session, disableAnimations: true);

      expect(find.byKey(const ValueKey('chat-turn-checklist-0')), findsOneWidget);
      expect(find.text('Đọc router'), findsOneWidget);
      expect(find.text('Chạy unit test'), findsOneWidget);
      expect(find.text('Đang chạy unit test'), findsOneWidget);
      expect(find.text('1/2 • 1 đang làm'), findsOneWidget);
    });

    test('extractLatestChecklistSteps cộng dồn TaskCreate và TaskUpdate theo taskId', () {
      final steps = [
        _step(
          index: 1,
          type: 'PLANNER_RESPONSE',
          content: '',
          tools: const [
            ToolCallInfo(
              name: 'TaskCreate',
              args: {'subject': 'Việc A', 'activeForm': 'Đang làm A'},
              summaryLabel: 'Tạo task: Việc A',
              repoTag: 'muop-agent',
              resultBrief: 'Task #10 created successfully: Việc A',
            ),
            ToolCallInfo(
              name: 'TaskCreate',
              args: {'subject': 'Việc B'},
              summaryLabel: 'Tạo task: Việc B',
              repoTag: 'muop-agent',
              resultBrief: 'Task #11 created successfully: Việc B',
            ),
            ToolCallInfo(
              name: 'TaskCreate',
              args: {'subject': 'Việc thừa'},
              summaryLabel: 'Tạo task: Việc thừa',
              repoTag: 'muop-agent',
              resultBrief: 'Task #12 created successfully: Việc thừa',
            ),
          ],
        ),
        _step(
          index: 2,
          type: 'PLANNER_RESPONSE',
          content: '',
          tools: const [
            ToolCallInfo(
              name: 'TaskUpdate',
              args: {'taskId': '10', 'status': 'completed'},
              summaryLabel: 'Cập nhật task #10 (completed)',
              repoTag: 'muop-agent',
            ),
            ToolCallInfo(
              name: 'TaskUpdate',
              args: {'taskId': '11', 'status': 'in_progress', 'activeForm': 'Đang xử lý B'},
              summaryLabel: 'Cập nhật task #11 (in_progress)',
              repoTag: 'muop-agent',
            ),
            ToolCallInfo(
              name: 'TaskUpdate',
              args: {'taskId': '12', 'status': 'deleted'},
              summaryLabel: 'Cập nhật task #12 (deleted)',
              repoTag: 'muop-agent',
            ),
          ],
        ),
      ];

      final list = extractLatestChecklistSteps(steps);
      expect(list.length, 2);
      expect(list[0].title, 'Việc A');
      expect(list[0].status, ChecklistStepStatus.done);
      expect(list[1].title, 'Việc B');
      expect(list[1].status, ChecklistStepStatus.inProgress);
      expect(list[1].activeForm, 'Đang xử lý B');
    });
  });
}
