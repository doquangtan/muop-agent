import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

const _answer = 'Đây là ảnh chụp màn hình hiện tại.';
const _agyShot = '/home/u/.local/share/muop-agent/uploads/1796-0.png';
const _claudeShot = '/home/u/proj/docs/screen.jpg';

ToolCallInfo _tool(String name, String? targetPath) => ToolCallInfo(
  name: name,
  args: const {},
  summaryLabel: name,
  targetPath: targetPath,
  repoTag: '',
);

AgentStep _step({
  required int index,
  required String type,
  required String content,
  List<ToolCallInfo> toolCalls = const [],
}) {
  return AgentStep(
    stepIndex: index,
    source: type == 'USER_INPUT' ? 'USER_EXPLICIT' : 'MODEL',
    type: type,
    status: 'DONE',
    createdAt: DateTime(2026, 12, 17, 10, 0, index),
    content: content,
    thinking: '',
    toolCalls: toolCalls,
    inputTokens: 0,
    outputTokens: 0,
    cacheReadTokens: 0,
    agentName: 'Coordinator',
    phase: AgentWorkflowPhase.contractDiscovery,
    vietnameseTitle: 'Trả lời',
    vietnameseDetail: '',
  );
}

ConversationSession _session(List<AgentStep> steps) {
  return ConversationSession(
    id: 'cid-shot-1',
    title: 'Chụp màn hình',
    createdAt: DateTime(2026, 12, 17, 9),
    updatedAt: DateTime(2026, 12, 17, 10),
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
  testWidgets('ảnh đọc bằng tool của agy hiện ở đầu thẻ AI, trên câu trả lời', (
    tester,
  ) async {
    await _pump(
      tester,
      _session([
        _step(index: 0, type: 'USER_INPUT', content: 'Xem ảnh này giúp tôi'),
        _step(
          index: 1,
          type: 'PLANNER_RESPONSE',
          content: '',
          toolCalls: [_tool('read_file', _agyShot)],
        ),
        _step(index: 2, type: 'PLANNER_RESPONSE', content: _answer),
      ]),
    );

    final images = find.byKey(const ValueKey('ai_images_0'));
    final answer = find.text(_answer);
    expect(images, findsOneWidget);
    expect(answer, findsOneWidget);
    expect(
      tester.getTopLeft(images).dy,
      lessThan(tester.getTopLeft(answer).dy),
    );
  });

  testWidgets('ảnh Claude đọc bằng tool Read cũng hiện ở đầu thẻ AI', (
    tester,
  ) async {
    await _pump(
      tester,
      _session([
        _step(index: 0, type: 'USER_INPUT', content: 'Đọc ảnh chụp'),
        _step(
          index: 1,
          type: 'PLANNER_RESPONSE',
          content: _answer,
          toolCalls: [_tool('Read', _claudeShot)],
        ),
      ]),
    );

    expect(find.byKey(const ValueKey('ai_images_0')), findsOneWidget);
    expect(find.text(_answer), findsOneWidget);
  });

  testWidgets('tool không đọc file ảnh thì không hiện khung ảnh', (
    tester,
  ) async {
    await _pump(
      tester,
      _session([
        _step(index: 0, type: 'USER_INPUT', content: 'Xin chào'),
        _step(
          index: 1,
          type: 'PLANNER_RESPONSE',
          content: _answer,
          toolCalls: [
            _tool('read_file', '/home/u/proj/lib/main.dart'),
            _tool('run_command', null),
          ],
        ),
      ]),
    );

    expect(find.byKey(const ValueKey('ai_images_0')), findsNothing);
    expect(find.text(_answer), findsOneWidget);
  });
}
