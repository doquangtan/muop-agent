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

ConversationSession _session(
  List<SubagentLane> lanes, {
  AgentStatus status = AgentStatus.completed,
  List<FileTouchRecord> filesTouched = const [],
}) {
  return ConversationSession(
    id: 'cid-subagent-panel',
    title: 'Test subagent đang chạy',
    createdAt: DateTime(2026, 12, 17, 9),
    updatedAt: DateTime(2026, 12, 17, 10),
    status: status,
    currentPhase: AgentWorkflowPhase.contractDiscovery,
    steps: const [],
    subagentLanes: lanes,
    filesTouched: filesTouched,
    commandsRun: const [],
    totalInputTokens: 0,
    totalOutputTokens: 0,
    totalCacheTokens: 0,
    source: 'agy',
  );
}

List<FileTouchRecord> _sampleFiles() => [
  for (var i = 0; i < 3; i++)
    FileTouchRecord(
      path: '/repo/file_$i.dart',
      action: 'EDIT',
      addedLines: 12,
      removedLines: 2,
      timestamp: DateTime(2026, 12, 17, 10, 0, i),
      agentName: 'Coordinator',
      repo: 'muop-agent',
      stepIndex: i,
    ),
];

Future<void> _pump(
  WidgetTester tester,
  ConversationSession session, {
  bool isSending = false,
  Size physicalSize = const Size(1400, 1000),
  double devicePixelRatio = 1.0,
  bool highContrast = false,
  bool disableAnimations = false,
}) async {
  tester.view.physicalSize = physicalSize;
  tester.view.devicePixelRatio = devicePixelRatio;
  addTearDown(tester.view.reset);
  Widget app = MaterialApp(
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
        isSending: isSending,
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
  );
  if (highContrast || disableAnimations) {
    app = MediaQuery(
      data: MediaQueryData(
        size: physicalSize / devicePixelRatio,
        devicePixelRatio: devicePixelRatio,
        highContrast: highContrast,
        disableAnimations: disableAnimations,
      ),
      child: app,
    );
  }
  await tester.pumpWidget(app);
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

  testWidgets(
    'desktop: Coordinator + sub-agent đang chạy + filesTouched ẩn/hiện sub-agent và không hiện tên file',
    (tester) async {
      await _pump(
        tester,
        _session(
          [
            _lane(name: 'Coordinator', status: AgentStatus.running),
            _lane(name: 'erp-app-agent', status: AgentStatus.running),
          ],
          status: AgentStatus.running,
          filesTouched: _sampleFiles(),
        ),
        isSending: true,
      );

      final toggle = find.byKey(const Key('task-banner-minimize-toggle'));
      expect(toggle, findsOneWidget);

      // Mặc định: hiện 2 tasks running, badge +1 sub, Coordinator; ẩn dòng sub-agent & tên file
      expect(find.text('2 tasks running'), findsOneWidget);
      expect(
        find.byKey(const Key('task-banner-subagent-count')),
        findsOneWidget,
      );
      expect(find.text('+1 sub'), findsOneWidget);
      expect(find.text('Coordinator'), findsOneWidget);
      expect(
        find.byKey(const Key('task-banner-running-subagents')),
        findsNothing,
      );
      expect(find.text('erp-app-agent'), findsNothing);
      expect(find.textContaining('file_'), findsNothing);
      expect(
        find.text('Chưa có tệp nào bị thay đổi trong phiên này.'),
        findsNothing,
      );

      // Bấm toggle: hiện dòng sub-agent đang chạy, vẫn KHÔNG hiện tên file thay đổi
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('task-banner-running-subagents')),
        findsOneWidget,
      );
      expect(find.text('erp-app-agent'), findsWidgets);
      expect(find.textContaining('file_'), findsNothing);
      expect(
        find.text('Chưa có tệp nào bị thay đổi trong phiên này.'),
        findsNothing,
      );

      // Bấm lại: ẩn lại danh sách sub-agent đang chạy
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('task-banner-running-subagents')),
        findsNothing,
      );
      expect(find.text('erp-app-agent'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'desktop: chỉ có sub-agent đang chạy thì toggle ẩn/hiện dòng sub-agent',
    (tester) async {
      await _pump(
        tester,
        _session([
          _lane(name: 'Coordinator', status: AgentStatus.completed),
          _lane(name: 'erp-app-agent', status: AgentStatus.running),
        ]),
      );

      final toggle = find.byKey(const Key('task-banner-minimize-toggle'));
      expect(find.text('1 task running'), findsOneWidget);
      expect(
        find.byKey(const Key('task-banner-subagent-count')),
        findsOneWidget,
      );
      expect(find.text('+1 sub'), findsOneWidget);
      expect(
        find.byKey(const Key('task-banner-running-subagents')),
        findsNothing,
      );

      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('task-banner-running-subagents')),
        findsOneWidget,
      );
      expect(find.text('erp-app-agent'), findsWidgets);

      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('task-banner-running-subagents')),
        findsNothing,
      );
      expect(find.text('erp-app-agent'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'desktop: chỉ có Coordinator đang chạy thì ẩn chevron và bấm header không mở tên file',
    (tester) async {
      await _pump(
        tester,
        _session(
          [_lane(name: 'Coordinator', status: AgentStatus.running)],
          status: AgentStatus.running,
          filesTouched: _sampleFiles(),
        ),
        isSending: true,
      );

      expect(find.text('1 task running'), findsOneWidget);
      expect(find.byIcon(Icons.keyboard_arrow_down_rounded), findsNothing);
      expect(find.byIcon(Icons.keyboard_arrow_up_rounded), findsNothing);
      expect(find.byKey(const Key('task-banner-subagent-count')), findsNothing);

      await tester.tap(find.byKey(const Key('task-banner-minimize-toggle')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('task-banner-running-subagents')),
        findsNothing,
      );
      expect(find.textContaining('file_'), findsNothing);
      expect(
        find.text('Chưa có tệp nào bị thay đổi trong phiên này.'),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'mobile: mặc định ẩn dòng sub-agent, bấm toggle hiện sub-agent và không hiện tên file',
    (tester) async {
      await _pump(
        tester,
        _session(
          [
            _lane(name: 'Coordinator', status: AgentStatus.running),
            _lane(name: 'erp-app-agent', status: AgentStatus.running),
          ],
          status: AgentStatus.running,
          filesTouched: _sampleFiles(),
        ),
        isSending: true,
        physicalSize: const Size(360 * 2.0, 640 * 2.0),
        devicePixelRatio: 2.0,
      );

      final toggle = find.byKey(const Key('task-banner-minimize-toggle'));
      expect(find.text('2 tasks running'), findsOneWidget);
      expect(find.text('+1 sub'), findsOneWidget);
      expect(
        find.byKey(const Key('task-banner-running-subagents')),
        findsNothing,
      );
      expect(find.textContaining('file_'), findsNothing);

      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('task-banner-running-subagents')),
        findsOneWidget,
      );
      expect(find.text('erp-app-agent'), findsWidgets);
      expect(find.textContaining('file_'), findsNothing);
      expect(
        find.text('Chưa có tệp nào bị thay đổi trong phiên này.'),
        findsNothing,
      );

      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('task-banner-running-subagents')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'highContrast và disableAnimations bật/tắt mượt, không exception',
    (tester) async {
      await _pump(
        tester,
        _session(
          [
            _lane(name: 'Coordinator', status: AgentStatus.running),
            _lane(name: 'erp-app-agent', status: AgentStatus.running),
          ],
          status: AgentStatus.running,
          filesTouched: _sampleFiles(),
        ),
        isSending: true,
        highContrast: true,
        disableAnimations: true,
      );

      final toggle = find.byKey(const Key('task-banner-minimize-toggle'));
      expect(
        find.byKey(const Key('task-banner-running-subagents')),
        findsNothing,
      );

      await tester.tap(toggle);
      await tester.pump();
      expect(
        find.byKey(const Key('task-banner-running-subagents')),
        findsOneWidget,
      );
      expect(find.text('erp-app-agent'), findsWidgets);
      expect(find.textContaining('file_'), findsNothing);

      await tester.tap(toggle);
      await tester.pump();
      expect(
        find.byKey(const Key('task-banner-running-subagents')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
