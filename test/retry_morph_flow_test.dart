import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/interactions/domain/interaction_entities.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Chuỗi trạng thái lịch gửi lại trên khung chat, bám theo cách server và app chuyển trạng thái:
/// quyết định → đang hẹn → đếm ngược (cùng một chỗ, có animation) → đang hủy → thoát, mở khung chat.
void main() {
  const cid = 'agy-1';

  ConversationSession session() => ConversationSession(
    id: cid,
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
    source: 'agy',
  );

  RetryDecision decision() => RetryDecision(
    conversationId: cid,
    provider: 'agy',
    reason: 'MODEL_CAPACITY_EXHAUSTED',
    attempt: 1,
    maxAttempts: 8,
    createdAt: DateTime(2026, 11, 29, 11),
  );

  PendingRetry retry({bool sending = false}) => PendingRetry(
    conversationId: cid,
    provider: 'agy',
    reason: 'Individual quota reached',
    retryAt: DateTime.now().add(const Duration(days: 4)),
    attempt: 1,
    maxAttempts: 8,
    waitSource: 'quota',
    waitDetail: 'Chờ reset quota',
    startedAt: DateTime.now(),
    sending: sending,
  );

  /// Dựng khung chat với trạng thái cho trước. Gọi lại với props khác để mô phỏng một chuyển trạng thái.
  Future<void> pump(
    WidgetTester tester, {
    List<RetryDecision> decisions = const [],
    PendingRetry? pending,
    Set<String> decisionBusy = const <String>{},
    Set<String> cancelling = const <String>{},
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
            session: session(),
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
            activeStream: null,
            pendingRetryDecisions: decisions,
            decisionBusyConversationIds: decisionBusy,
            pendingRetry: pending,
            cancellingRetryConversationIds: cancelling,
            onCancelRetry: () async {},
            onConfirmRetryDecision: (_) async => (ok: true, message: ''),
            onDismissRetryDecision: () async {},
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

  bool composerEnabled(WidgetTester tester) =>
      tester
          .widget<TextField>(find.byKey(const Key('composer-text-field')))
          .enabled ??
      true;

  testWidgets('quyết định → đang hẹn → đếm ngược: đổi tại chỗ, không mất', (
    tester,
  ) async {
    await pump(tester, decisions: [decision()]);
    expect(find.byKey(const Key('retry-decision-card')), findsOneWidget);
    expect(composerEnabled(tester), isTrue);

    // Bấm "Hẹn gửi lại": thẻ hiện trạng thái đang hẹn, nút khóa
    await pump(tester, decisions: [decision()], decisionBusy: {cid});
    expect(find.text('Đang hẹn…'), findsOneWidget);
    final confirm = tester.widget<FilledButton>(
      find.byKey(const Key('retry-decision-confirm')),
    );
    expect(confirm.onPressed, isNull);

    // Server trả lịch: thẻ chuyển thành đếm ngược, khung chat bị khóa
    await pump(tester, pending: retry());
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const Key('retry-decision-card')), findsNothing);
    expect(find.byKey(const Key('pending-send-strip')), findsOneWidget);
    expect(composerEnabled(tester), isFalse);
  });

  testWidgets('đang hủy → thoát đếm ngược → mở khung chat', (tester) async {
    await pump(tester, pending: retry());
    expect(composerEnabled(tester), isFalse);

    // Bấm Hủy: thanh hiện "Đang hủy", chưa mở khung chat
    await pump(tester, pending: retry(), cancelling: {cid});
    expect(find.text('Đang hủy lịch…'), findsOneWidget);
    expect(composerEnabled(tester), isFalse);

    // Server xác nhận đã hủy: thanh thu gọn và khung chat mở lại
    await pump(tester);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byKey(const Key('pending-send-strip')), findsNothing);
    expect(composerEnabled(tester), isTrue);
    expect(find.byKey(const Key('composer-blocked')), findsNothing);
  });

  testWidgets('đang gửi lại: hiện trạng thái gửi, chưa mở khung chat', (
    tester,
  ) async {
    await pump(tester, pending: retry(sending: true));
    expect(find.text('Đang gửi lại…'), findsOneWidget);
    expect(find.text('Đang gửi lại tin nhắn, vui lòng chờ.'), findsOneWidget);
    expect(composerEnabled(tester), isFalse);
  });
}
