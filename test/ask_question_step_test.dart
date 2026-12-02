import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

const _planText = 'KẾ HOẠCH-ĐẦY-ĐỦ: bảng endpoint và luồng dữ liệu';
const _finalText = 'Kế hoạch đã trình bày ở trên.';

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

ConversationSession _session(List<AgentStep> steps) {
  return ConversationSession(
    id: 'cid-agy-question',
    title: 'Test câu hỏi agy',
    createdAt: DateTime(2026, 12, 2, 9),
    updatedAt: DateTime(2026, 12, 2, 10),
    status: AgentStatus.completed,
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

Future<void> _pump(WidgetTester tester, ConversationSession session) async {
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
  );
  await tester.pump(const Duration(milliseconds: 300));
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

  testWidgets('bước không có ask_question không được hiện thêm', (
    tester,
  ) async {
    await _pump(
      tester,
      _session([
        userStep,
        _step(index: 1, type: 'PLANNER_RESPONSE', content: _planText),
        _step(index: 2, type: 'PLANNER_RESPONSE', content: _finalText),
      ]),
    );

    expect(find.textContaining(_planText), findsNothing);
    expect(find.textContaining(_finalText), findsOneWidget);
  });
}
