import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/authenticated_network_image.dart';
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

Future<void> _pump(
  WidgetTester tester,
  ConversationSession session, {
  Size size = const Size(1400, 1000),
  bool peer = false,
}) async {
  tester.view.physicalSize = size;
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
          isPeerSession: peer,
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

Iterable<String> _urls(WidgetTester tester, String key) => tester
    .widgetList<AuthenticatedNetworkImage>(
      find.descendant(
        of: find.byKey(ValueKey(key)),
        matching: find.byType(AuthenticatedNetworkImage),
      ),
    )
    .map((widget) => widget.url);

void main() {
  testWidgets('Codex trên mobile chuyển URL qua bridge đúng một lần', (
    tester,
  ) async {
    const user = '/api/chat/attachment?cid=c&codex=user-0&i=0';
    const shot = '/api/bridge/attachment?cid=c&codex=tool-c1&i=0';
    await _pump(
      tester,
      _session([
        _step(
          index: 0,
          type: 'USER_INPUT',
          content: 'Xem ảnh',
        ).copyWith(imageUrls: [user], imageCount: 1),
        _step(
          index: 1,
          type: 'PLANNER_RESPONSE',
          content: _answer,
          toolCalls: [_tool('exec', null)],
        ).copyWith(imageUrls: [shot], imageCount: 1),
      ]).copyWith(source: 'codex'),
      size: const Size(360, 844),
      peer: true,
    );
    expect(_urls(tester, 'user_images_0'), [
      '/api/bridge/attachment?cid=c&codex=user-0&i=0',
    ]);
    expect(_urls(tester, 'ai_images_0'), [shot]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Codex tách ảnh người gửi và các ảnh của cùng một Action', (
    tester,
  ) async {
    const user = '/api/chat/attachment?cid=c&codex=user-0&i=0';
    const shots = [
      '/api/chat/attachment?cid=c&codex=tool-c1&i=0',
      '/api/chat/attachment?cid=c&codex=tool-c1&i=1',
    ];
    await _pump(
      tester,
      _session([
        _step(
          index: 0,
          type: 'USER_INPUT',
          content: '',
        ).copyWith(imageUrls: [user], imageCount: 1),
        _step(
          index: 1,
          type: 'PLANNER_RESPONSE',
          content: '',
          toolCalls: [_tool('exec', '/tmp/old.png')],
        ).copyWith(imageUrls: shots, imageCount: 2),
        _step(index: 2, type: 'PLANNER_RESPONSE', content: _answer),
      ]).copyWith(source: 'codex'),
    );
    expect(_urls(tester, 'user_images_0'), [user]);
    expect(_urls(tester, 'ai_images_0'), shots);
    await tester.tap(find.textContaining(RegExp(r'^\d+ actions?$')).first);
    await tester.pumpAndSettle();
    expect(_urls(tester, 'turn-action-1-tool-exec'), shots);
    await tester.tap(find.byType(AuthenticatedNetworkImage).last);
    await tester.pumpAndSettle();
    expect(find.byType(InteractiveViewer), findsOneWidget);
  });

  testWidgets('Codex chuyển file URI trong Actions thành URL tải ảnh', (
    tester,
  ) async {
    await _pump(
      tester,
      _session([
        _step(index: 0, type: 'USER_INPUT', content: 'Kiểm tra'),
        _step(
          index: 1,
          type: 'PLANNER_RESPONSE',
          content: _answer,
          toolCalls: [_tool('view_image', 'file:///tmp/file%201.png')],
        ),
      ]).copyWith(source: 'codex'),
    );
    expect(_urls(tester, 'ai_images_0'), [
      '/api/chat/attachment?path=%2Ftmp%2Ffile+1.png',
    ]);
  });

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
