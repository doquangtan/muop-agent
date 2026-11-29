import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/interactions/domain/interaction_entities.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Lịch gửi lại (quota) của conversation đang mở phải hiện đếm ngược trong khung chat,
/// kể cả khi session đã hoàn tất.
void main() {
  ConversationSession session(String id) => ConversationSession(
    id: id,
    title: 'agy test',
    createdAt: DateTime(2026, 11, 29, 9),
    updatedAt: DateTime(2026, 11, 29, 10),
    status: AgentStatus.completed,
    currentPhase: AgentWorkflowPhase.contractDiscovery,
    steps: const [],
    subagentLanes: const [],
    filesTouched: const [],
    commandsRun: const [],
    totalInputTokens: 0,
    totalOutputTokens: 0,
    totalCacheTokens: 0,
    source: 'agy',
  );

  PendingRetry retry(String cid) => PendingRetry(
    conversationId: cid,
    provider: 'agy',
    reason: 'Individual quota reached',
    retryAt: DateTime.now().add(const Duration(days: 4)),
    attempt: 1,
    maxAttempts: 8,
    waitSource: 'quota',
    waitDetail: 'Chờ reset quota · Weekly Limit Remaining',
    resetAt: DateTime.now().add(const Duration(days: 4)),
    startedAt: DateTime.now(),
  );

  Future<void> pumpCanvas(
    WidgetTester tester, {
    required String sessionId,
    required PendingRetry? pending,
    ChatTurnStreamState? activeStream,
    List<ScheduledSend> schedules = const [],
  }) async {
    tester.view.physicalSize = const Size(1200, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF00897B),
          brightness: Brightness.light,
        ),
        home: Scaffold(
          body: ChatCanvasView(
            session: session(sessionId),
            projects: const <ProjectWorkspace>[],
            selectedProject: null,
            availableAgents: const ['Coordinator'],
            availableModels: const ['agy:gemini-4-hydrogen-high'],
            quotaScope: 'agy',
            quotaReports: const <String, QuotaReport>{},
            selectedAgent: 'Coordinator',
            selectedModel: 'agy:gemini-4-hydrogen-high',
            isNewConversationMode: false,
            isSending: false,
            activeStream: activeStream,
            pendingRetry: pending,
            onCancelRetry: () async {},
            pendingSchedules: schedules,
            onCancelSchedule: (_) async => true,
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

  testWidgets(
    'session đã hoàn tất + lịch gửi lại: hiện đếm ngược trong khung chat',
    (tester) async {
      await pumpCanvas(tester, sessionId: 'agy-1', pending: retry('agy-1'));
      expect(find.byKey(const Key('pending-send-strip')), findsOneWidget);
    },
  );

  testWidgets(
    'còn stream isRunning tồn đọng: đếm ngược vẫn hiện ở thanh ghim',
    (tester) async {
      await pumpCanvas(
        tester,
        sessionId: 'agy-1',
        pending: retry('agy-1'),
        activeStream: ChatTurnStreamState(
          conversationId: 'agy-1',
          projectPath: '/tmp',
          userPrompt: 'hi',
          streamingText: '',
          isRunning: true,
          activeStepType: 'starting',
          startedAt: DateTime.now(),
          error: '',
        ),
      );
      // Thanh đếm ngược nằm ở thanh ghim nên vẫn hiện dù khung nhập bị ẩn
      expect(find.byKey(const Key('pending-send-strip')), findsOneWidget);
    },
  );

  ScheduledSend scheduled(String cid) => ScheduledSend(
    id: 'sched-$cid',
    conversationId: cid,
    projectPath: '/tmp',
    model: 'agy:gemini-4-hydrogen-high',
    agentName: '',
    prompt: 'làm tiếp',
    runAt: DateTime.now().add(const Duration(minutes: 30)),
    createdAt: DateTime.now(),
  );

  bool composerEnabled(WidgetTester tester) {
    final field = tester.widget<TextField>(
      find.byKey(const Key('composer-text-field')),
    );
    return field.enabled ?? true;
  }

  testWidgets(
    'đang đếm ngược gửi lại: khóa khung chat cho tới khi hủy hoặc gửi',
    (tester) async {
      await pumpCanvas(tester, sessionId: 'agy-1', pending: retry('agy-1'));
      expect(composerEnabled(tester), isFalse);
      expect(find.byKey(const Key('composer-blocked')), findsOneWidget);
    },
  );

  testWidgets(
    'tin hẹn giờ hiện trong thanh ghim cùng widget với đếm ngược gửi lại',
    (tester) async {
      await pumpCanvas(
        tester,
        sessionId: 'agy-1',
        pending: null,
        schedules: [scheduled('agy-1')],
      );
      expect(find.byKey(const Key('pending-send-strip')), findsOneWidget);
      expect(find.textContaining('Hẹn gửi lúc'), findsOneWidget);
      expect(composerEnabled(tester), isFalse);
    },
  );

  testWidgets('retry và hẹn giờ cùng lúc: hiện hai dải đếm ngược', (
    tester,
  ) async {
    await pumpCanvas(
      tester,
      sessionId: 'agy-1',
      pending: retry('agy-1'),
      schedules: [scheduled('agy-1')],
    );
    expect(find.byKey(const Key('pending-send-strip')), findsNWidgets(2));
  });

  testWidgets('lịch của conversation khác không khóa khung chat này', (
    tester,
  ) async {
    await pumpCanvas(tester, sessionId: 'agy-1', pending: retry('agy-2'));
    expect(find.byKey(const Key('pending-send-strip')), findsNothing);
    expect(composerEnabled(tester), isTrue);
  });
}
