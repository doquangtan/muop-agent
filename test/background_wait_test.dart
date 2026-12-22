import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Lượt đã xong nhưng còn tác vụ nền: stream `background_wait` vẫn "đang chạy", khung chat khóa, nút dừng bấm được.
void main() {
  ChatTurnStreamState waiting({List<BackgroundTask>? tasks}) =>
      ChatTurnStreamState(
        conversationId: 'cid-bg-1',
        projectPath: '/tmp/p',
        userPrompt: 'build',
        streamingText: 'Đã chạy nền.',
        isRunning: true,
        activeStepType: 'background_wait',
        startedAt: DateTime(2026, 12, 11, 9),
        backgroundTasks:
            tasks ??
            const [
              BackgroundTask(
                id: 't1',
                description: 'flutter build apk',
                startedAt: '2026-12-11T09:00:00Z',
              ),
            ],
      );

  test('backgroundTasks đọc và ghi JSON, thiếu trường thì rỗng', () {
    final state = ChatTurnStreamState.fromJson({
      'conversationId': 'c',
      'projectPath': '/p',
      'userPrompt': '',
      'streamingText': '',
      'isRunning': true,
      'activeStepType': 'background_wait',
      'startedAt': '2026-12-11T09:00:00Z',
      'backgroundTasks': [
        {
          'id': 'a',
          'description': 'build',
          'startedAt': '2026-12-11T09:00:00Z',
        },
        {'id': 'b', 'description': ''},
      ],
    });
    expect(state.backgroundTasks.map((t) => t.id), ['a', 'b']);
    expect(state.toJson()['backgroundTasks'], hasLength(2));
    final old = ChatTurnStreamState.fromJson({
      'conversationId': 'c',
      'isRunning': false,
    });
    expect(old.backgroundTasks, isEmpty);
    expect(state.copyWith(backgroundTasks: const []).backgroundTasks, isEmpty);
  });

  ConversationSession session() => ConversationSession(
    id: 'cid-bg-1',
    title: 'BG',
    createdAt: DateTime(2026, 12, 11, 8),
    updatedAt: DateTime(2026, 12, 11, 9),
    status: AgentStatus.running,
    currentPhase: AgentWorkflowPhase.completed,
    steps: const [],
    subagentLanes: const [],
    filesTouched: const [],
    commandsRun: const [],
    totalInputTokens: 0,
    totalOutputTokens: 0,
    totalCacheTokens: 0,
    source: 'claude-cli',
  );

  Future<void> pump(WidgetTester tester, ChatTurnStreamState stream) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: ChatCanvasView(
            session: session(),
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
            activeStream: stream,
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
  }

  testWidgets('chờ tác vụ nền: hiện nhãn, ô nhập vẫn gõ được, có nút dừng', (
    tester,
  ) async {
    await pump(tester, waiting());
    expect(find.text('Đang chờ tác vụ nền: flutter build apk'), findsOneWidget);
    final field = tester.widget<TextField>(
      find.byKey(const Key('composer-text-field')),
    );
    expect(field.readOnly, isFalse, reason: 'đang chạy vẫn gửi chèn được');
    // Nút dừng nằm ở thanh dưới header (gọi onStopTurn đã có test riêng ở composer_stop_tap_test.dart)
    expect(find.byKey(const Key('composer-stop-button')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('nhiều tác vụ nền: hiện tác vụ đầu và số còn lại', (
    tester,
  ) async {
    await pump(
      tester,
      waiting(
        tasks: const [
          BackgroundTask(id: 'a', description: 'build'),
          BackgroundTask(id: 'b', description: 'test'),
          BackgroundTask(id: 'c', description: 'lint'),
        ],
      ),
    );
    expect(find.text('Đang chờ tác vụ nền: build (+2)'), findsOneWidget);
  });

  testWidgets(
    'đổi số tác vụ nền thì nhãn được dựng lại dù transcript chưa đổi',
    (tester) async {
      await pump(tester, waiting());
      expect(
        find.text('Đang chờ tác vụ nền: flutter build apk'),
        findsOneWidget,
      );
      await pump(
        tester,
        waiting(
          tasks: const [
            BackgroundTask(id: 'x', description: 'khác'),
            BackgroundTask(id: 'y', description: 'nữa'),
          ],
        ),
      );
      expect(find.text('Đang chờ tác vụ nền: khác (+1)'), findsOneWidget);
    },
  );

  testWidgets('chỉ có lần đánh thức đã hẹn: nhãn đánh thức, không nói là tác vụ nền', (
    tester,
  ) async {
    await pump(
      tester,
      waiting(
        tasks: const [
          BackgroundTask(
            id: 'wakeup:2026-12-22T06:30:00Z',
            description: 'Đánh thức lúc 13:30: kiểm tra kế hoạch PM',
          ),
        ],
      ),
    );
    expect(
      find.text('Đang chờ · Đánh thức lúc 13:30: kiểm tra kế hoạch PM'),
      findsOneWidget,
    );
    expect(find.textContaining('tác vụ nền'), findsNothing);
    // Vẫn đang chạy: ô nhập gõ được và có nút dừng
    final field = tester.widget<TextField>(
      find.byKey(const Key('composer-text-field')),
    );
    expect(field.readOnly, isFalse);
    expect(find.byKey(const Key('composer-stop-button')), findsOneWidget);
  });
}
