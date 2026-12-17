import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Lượt đã trả lời xong (Coordinator không còn chạy) nhưng subagent gọi trước đó vẫn đang làm việc
/// thì thanh tác vụ phải báo còn tác vụ đang chạy. Đây là chỗ người dùng thấy subagent vẫn chạy.
SubagentLane _lane({required String name, required AgentStatus status}) {
  return SubagentLane(
    id: name,
    name: name,
    role: name,
    targetRepo: '',
    status: status,
    currentPhase: AgentWorkflowPhase.contractDiscovery,
    currentStepIndex: 0,
    currentActionText: '',
    currentToolName: '',
    promptBrief: '',
    steps: const [],
    progress: 0.5,
    filesModified: const [],
    parentId: 'Coordinator',
    spawned: true,
  );
}

ConversationSession _session(List<SubagentLane> lanes) {
  return ConversationSession(
    id: 'cid-subagent-panel',
    title: 'Test subagent đang chạy',
    createdAt: DateTime(2026, 12, 17, 9),
    updatedAt: DateTime(2026, 12, 17, 10),
    status: AgentStatus.completed,
    currentPhase: AgentWorkflowPhase.contractDiscovery,
    steps: const [],
    subagentLanes: lanes,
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
          outgoingMessages: const [],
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
  testWidgets(
    'lượt đã xong mà subagent còn chạy thì báo còn tác vụ đang chạy',
    (tester) async {
      await _pump(
        tester,
        _session([
          _lane(name: 'Coordinator', status: AgentStatus.completed),
          _lane(name: 'erp-app-agent', status: AgentStatus.running),
        ]),
      );
      expect(find.text('1 task running'), findsOneWidget);
    },
  );

  testWidgets('subagent đã xong thì không báo tác vụ đang chạy', (
    tester,
  ) async {
    await _pump(
      tester,
      _session([
        _lane(name: 'Coordinator', status: AgentStatus.completed),
        _lane(name: 'erp-app-agent', status: AgentStatus.completed),
      ]),
    );
    expect(find.text('1 task running'), findsNothing);
    expect(find.text('0 tasks running'), findsNothing);
  });
}
