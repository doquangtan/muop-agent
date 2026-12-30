import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

const _planText = 'KẾ HOẠCH-ĐẦY-ĐỦ: bảng endpoint và luồng dữ liệu';
const _finalText = 'Kế hoạch đã trình bày ở trên.';
const _checkText = 'Đang kiểm tra mã nguồn.';
const _editText = 'Đã sửa xong file.';
const _doneText = 'Hoàn tất kiểm thử.';

AgentStep _step({
  required int index,
  required String type,
  required String content,
  List<ToolCallInfo> tools = const [],
}) {
  return AgentStep(
    stepIndex: index,
    source: type == 'USER_INPUT' ? 'USER_EXPLICIT' : 'MODEL',
    type: type,
    status: 'DONE',
    createdAt: DateTime(2026, 12, 2, 10, 0, index),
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

const _askTool = ToolCallInfo(
  name: 'ask_question',
  args: {},
  summaryLabel: 'Hỏi',
  repoTag: '',
);

const _viewTool = ToolCallInfo(
  name: 'view_file',
  args: {},
  summaryLabel: 'Xem tệp',
  repoTag: '',
);

ConversationSession _session(
  List<AgentStep> steps, {
  AgentStatus status = AgentStatus.completed,
}) {
  return ConversationSession(
    id: 'cid-agy-question',
    title: 'Test câu hỏi agy',
    createdAt: DateTime(2026, 12, 2, 9),
    updatedAt: DateTime(2026, 12, 2, 10),
    status: status,
    currentPhase: AgentWorkflowPhase.contractDiscovery,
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

/// Dựng (hoặc dựng lại) ChatCanvasView. Gọi lần hai với cùng cây widget để
/// mô phỏng việc chuyển từ đang stream sang kết thúc stream.
Future<void> _pump(
  WidgetTester tester,
  ConversationSession session, {
  ChatTurnStreamState? activeStream,
}) async {
  tester.view.physicalSize = const Size(1400, 1000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF00897B),
        brightness: Brightness.light,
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
          isSending: activeStream != null,
          activeStream: activeStream,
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
}

/// Kiểm tra các đoạn văn xuất hiện đúng thứ tự từ trên xuống dưới.
void _expectInOrder(WidgetTester tester, List<String> texts) {
  final tops = [
    for (final t in texts) tester.getTopLeft(find.textContaining(t)).dy,
  ];
  for (var i = 1; i < tops.length; i++) {
    expect(
      tops[i],
      greaterThan(tops[i - 1]),
      reason: '"${texts[i]}" phải hiện dưới "${texts[i - 1]}"',
    );
  }
}

ChatTurnStreamState _runningStream(String streamingText) {
  return ChatTurnStreamState(
    conversationId: 'cid-agy-question',
    projectPath: '/tmp',
    userPrompt: 'Chuyển bếp thành addons',
    streamingText: streamingText,
    isRunning: true,
    activeStepType: 'PLANNER_RESPONSE',
    startedAt: DateTime(2026, 12, 2, 10, 0),
  );
}

void main() {
  final userStep = _step(
    index: 0,
    type: 'USER_INPUT',
    content: 'Chuyển bếp thành addons',
  );

  testWidgets('nội dung bước kèm ask_question hiện trong thẻ AI', (
    tester,
  ) async {
    await _pump(
      tester,
      _session([
        userStep,
        _step(
          index: 1,
          type: 'PLANNER_RESPONSE',
          content: _planText,
          tools: const [_askTool],
        ),
        _step(index: 2, type: 'PLANNER_RESPONSE', content: _finalText),
      ]),
    );

    expect(find.textContaining(_planText), findsOneWidget);
    expect(find.textContaining(_finalText), findsOneWidget);
  });

  testWidgets('bước trả lời cuối có ask_question không bị hiện hai lần', (
    tester,
  ) async {
    await _pump(
      tester,
      _session([
        userStep,
        _step(
          index: 1,
          type: 'PLANNER_RESPONSE',
          content: _finalText,
          tools: const [_askTool],
        ),
      ]),
    );

    expect(find.textContaining(_finalText), findsOneWidget);
  });

  testWidgets(
    'khi kết thúc stream, các phản hồi không có ask_question được ghép đủ theo thứ tự thời gian',
    (tester) async {
      await _pump(
        tester,
        _session([
          userStep,
          _step(index: 1, type: 'PLANNER_RESPONSE', content: _checkText),
          // Bước rỗng chỉ có tool call: không hiện nội dung, không làm vỡ thứ tự
          _step(
            index: 2,
            type: 'PLANNER_RESPONSE',
            content: '',
            tools: const [_viewTool],
          ),
          _step(index: 3, type: 'PLANNER_RESPONSE', content: _editText),
          _step(index: 4, type: 'PLANNER_RESPONSE', content: _doneText),
        ]),
      );

      expect(find.textContaining(_checkText), findsOneWidget);
      expect(find.textContaining(_editText), findsOneWidget);
      expect(find.textContaining(_doneText), findsOneWidget);
      _expectInOrder(tester, [_checkText, _editText, _doneText]);
    },
  );

  testWidgets('hai bước PLANNER_RESPONSE liên tiếp trùng nội dung chỉ hiện một lần', (
    tester,
  ) async {
    await _pump(
      tester,
      _session([
        userStep,
        _step(index: 1, type: 'PLANNER_RESPONSE', content: _checkText),
        _step(index: 2, type: 'PLANNER_RESPONSE', content: _checkText),
        _step(index: 3, type: 'PLANNER_RESPONSE', content: _editText),
      ]),
    );

    expect(find.textContaining(_checkText), findsOneWidget);
    expect(find.textContaining(_editText), findsOneWidget);
    _expectInOrder(tester, [_checkText, _editText]);
  });

  testWidgets(
    'chuyển từ đang stream sang kết thúc stream hiện đủ các phản hồi trong lượt',
    (tester) async {
      final steps = [
        userStep,
        _step(index: 1, type: 'PLANNER_RESPONSE', content: _checkText),
        _step(index: 2, type: 'PLANNER_RESPONSE', content: _editText),
        _step(index: 3, type: 'PLANNER_RESPONSE', content: _doneText),
      ];

      // Đang stream: bong bóng hiện đoạn cuối đang gõ. Dùng find.text (khớp đúng nội dung)
      // vì nhãn trạng thái "Bước #3: … — Hoàn tất kiểm thử." cũng chứa chuỗi này.
      await _pump(
        tester,
        _session(steps, status: AgentStatus.running),
        activeStream: _runningStream(_doneText),
      );
      expect(find.text(_doneText), findsOneWidget);

      // Kết thúc stream: bong bóng ghép lại toàn bộ phản hồi của lượt
      await _pump(tester, _session(steps));
      await tester.pumpAndSettle();

      expect(find.textContaining(_checkText), findsOneWidget);
      expect(find.textContaining(_editText), findsOneWidget);
      expect(find.textContaining(_doneText), findsOneWidget);
      _expectInOrder(tester, [_checkText, _editText, _doneText]);
    },
  );
}
