import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/interactions/domain/interaction_entities.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Khung chat của conversation có tin đang hẹn giờ: mọi điều khiển nhập bị khóa
/// cho tới khi hủy hẹn giờ (hoặc tin đã gửi). Conversation khác không bị ảnh hưởng.
void main() {
  ConversationSession session(String id) => ConversationSession(
        id: id,
        title: 'Test',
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
        source: 'claude-cli',
      );

  ScheduledSend scheduled(String cid, {DateTime? runAt}) => ScheduledSend(
        id: 'sched-$cid',
        conversationId: cid,
        projectPath: '/tmp',
        model: 'claude-cli:claude-haiku-5-5',
        agentName: '',
        prompt: 'làm tiếp',
        runAt: runAt ?? DateTime.now().add(const Duration(minutes: 30)),
        createdAt: DateTime.now(),
      );

  Future<void> pumpCanvas(
    WidgetTester tester, {
    required String sessionId,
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
            availableModels: const ['claude-cli:claude-haiku-5-5-low'],
            quotaScope: 'claude',
            quotaReports: const <String, QuotaReport>{},
            selectedAgent: 'Coordinator',
            selectedModel: 'claude-cli:claude-haiku-5-5-low',
            isNewConversationMode: false,
            isSending: false,
            activeStream: null,
            pendingSchedules: schedules,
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

  Finder composerField() => find.byWidgetPredicate(
        (w) =>
            w is TextField &&
            (w.decoration?.hintText?.startsWith('Ask anything') ?? false),
      );

  /// Nút IconButton có tooltip [tip]; `onPressed == null` nghĩa là đang bị khóa
  IconButton iconButtonByTooltip(WidgetTester tester, String tip) {
    return tester.widget<IconButton>(
      find.ancestor(
        of: find.byTooltip(tip),
        matching: find.byType(IconButton),
      ),
    );
  }

  testWidgets('có tin hẹn giờ của conversation đang mở thì khóa toàn bộ khung chat',
      (tester) async {
    await pumpCanvas(
      tester,
      sessionId: 'conv-1',
      schedules: [scheduled('conv-1')],
    );

    expect(find.byKey(const Key('composer-blocked')), findsOneWidget);
    expect(
      find.textContaining('Đang hẹn giờ gửi lúc'),
      findsOneWidget,
    );
    expect(find.textContaining('Hủy hẹn giờ để nhắn tiếp'), findsOneWidget);
    expect(tester.widget<TextField>(composerField()).enabled, isFalse);
    expect(iconButtonByTooltip(tester, 'Gửi tin nhắn (Enter)').onPressed, isNull);
    expect(iconButtonByTooltip(tester, 'Hẹn giờ gửi').onPressed, isNull);
    expect(iconButtonByTooltip(tester, 'Đính kèm ảnh').onPressed, isNull);
    expect(iconButtonByTooltip(tester, 'Lệnh / & Kỹ năng').onPressed, isNull);
  });

  testWidgets('lịch của conversation khác không khóa khung chat này', (tester) async {
    await pumpCanvas(
      tester,
      sessionId: 'conv-1',
      schedules: [scheduled('conv-2')],
    );

    expect(find.byKey(const Key('composer-blocked')), findsNothing);
    expect(tester.widget<TextField>(composerField()).enabled, isTrue);
    expect(iconButtonByTooltip(tester, 'Gửi tin nhắn (Enter)').onPressed, isNotNull);
    expect(iconButtonByTooltip(tester, 'Hẹn giờ gửi').onPressed, isNotNull);
  });

  testWidgets('hủy hẹn giờ (không còn lịch) thì khung chat mở lại', (tester) async {
    await pumpCanvas(
      tester,
      sessionId: 'conv-1',
      schedules: [scheduled('conv-1')],
    );
    expect(tester.widget<TextField>(composerField()).enabled, isFalse);

    await pumpCanvas(tester, sessionId: 'conv-1');
    expect(find.byKey(const Key('composer-blocked')), findsNothing);
    expect(tester.widget<TextField>(composerField()).enabled, isTrue);
    expect(iconButtonByTooltip(tester, 'Gửi tin nhắn (Enter)').onPressed, isNotNull);
  });

  testWidgets('nhiều lịch cùng conversation: hiện giờ gửi sớm nhất', (tester) async {
    // Cùng ngày hôm nay: chỉ hiện giờ, không kèm ngày (xem formatScheduleTime)
    final today = DateTime.now();
    final early = DateTime(today.year, today.month, today.day, 14, 5, 0);
    await pumpCanvas(
      tester,
      sessionId: 'conv-1',
      schedules: [
        scheduled(
          'conv-1',
          runAt: DateTime(today.year, today.month, today.day, 15, 0, 0),
        ),
        scheduled('conv-1', runAt: early),
      ],
    );
    expect(
      find.textContaining('Đang hẹn giờ gửi lúc 14:05:00'),
      findsOneWidget,
    );
  });
}
