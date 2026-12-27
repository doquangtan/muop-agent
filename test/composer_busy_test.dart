import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/interactions/domain/interaction_entities.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Hẹn giờ và hủy vẫn chờ máy chủ xác nhận, nhưng khi bấm phải có trạng thái đang xử lý ngay.
void main() {
  ConversationSession session() => ConversationSession(
    id: 'conv-1',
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

  ScheduledSend scheduled() => ScheduledSend(
    id: 'sched-1',
    conversationId: 'conv-1',
    projectPath: '/tmp',
    model: 'agy:gemini-4-hydrogen-high',
    agentName: '',
    prompt: 'làm tiếp',
    runAt: DateTime.now().add(const Duration(minutes: 30)),
    createdAt: DateTime.now(),
  );

  Future<void> pumpCanvas(
    WidgetTester tester, {
    List<ScheduledSend> schedules = const [],
    Set<String> cancellingScheduleIds = const <String>{},
    bool schedulingInFlight = false,
    Future<({bool ok, String message})> Function(String, int)? onSchedule,
    Future<bool> Function(String)? onCancel,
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
            pendingSchedules: schedules,
            cancellingScheduleIds: cancellingScheduleIds,
            schedulingInFlight: schedulingInFlight,
            onScheduleSend: onSchedule,
            onCancelSchedule: onCancel,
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

  /// Số spinner của thanh bận, không tính spinner tải riêng của picker tài khoản agy
  /// ("Đang tải tài khoản agy…") và của chip quyền ("permission-mode-loading").
  int busySpinnerCount() {
    int inside(Key key) => find
        .descendant(
          of: find.byKey(key),
          matching: find.byType(ThrottledSpinner),
        )
        .evaluate()
        .length;
    return find.byType(ThrottledSpinner).evaluate().length -
        inside(const Key('agy-account-picker')) -
        inside(const ValueKey('permission-mode-loading'));
  }

  Finder composerField() => find.byKey(const Key('composer-text-field'));

  String composerText(WidgetTester tester) =>
      tester.widget<TextField>(composerField()).controller!.text;

  Future<void> submitSchedule(WidgetTester tester, String text) async {
    await tester.enterText(composerField(), text);
    await tester.pump();
    await tester.tap(find.byTooltip('Hẹn giờ gửi'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('1 phút'));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Hẹn giờ gửi'));
    await tester.pump();
  }

  testWidgets(
    'đang đặt lịch: thanh hiện spinner và nhãn ngay, không đợi máy chủ',
    (tester) async {
      await pumpCanvas(tester, schedulingInFlight: true);
      expect(find.text('Đang đặt lịch hẹn'), findsOneWidget);
      expect(find.text('Đang gửi lên máy chủ…'), findsOneWidget);
      expect(busySpinnerCount(), 1);
    },
  );

  testWidgets(
    'bấm hẹn giờ: giữ nội dung trong ô nhập cho tới khi máy chủ xác nhận',
    (tester) async {
      final never = Completer<({bool ok, String message})>();
      await pumpCanvas(tester, onSchedule: (_, _) => never.future);

      await submitSchedule(tester, 'làm tiếp');
      await tester.pump(const Duration(milliseconds: 300));

      expect(composerText(tester), 'làm tiếp');
    },
  );

  testWidgets('máy chủ từ chối hẹn giờ: giữ nội dung để gửi lại', (
    tester,
  ) async {
    await pumpCanvas(
      tester,
      onSchedule: (_, _) async => (ok: false, message: 'Lỗi thử'),
    );
    await submitSchedule(tester, 'làm tiếp');
    await tester.pumpAndSettle();
    expect(composerText(tester), 'làm tiếp');
  });

  testWidgets('đang hủy: thanh hiện "Đang hủy lịch", nút Hủy bị khóa', (
    tester,
  ) async {
    await pumpCanvas(
      tester,
      schedules: [scheduled()],
      cancellingScheduleIds: {'sched-1'},
    );
    expect(find.text('Đang hủy lịch…'), findsOneWidget);
    expect(busySpinnerCount(), 1);
    final cancelButton = tester.widget<TextButton>(
      find.ancestor(of: find.text('Hủy'), matching: find.byType(TextButton)),
    );
    expect(cancelButton.onPressed, isNull);
  });

  testWidgets('hủy được máy chủ xác nhận: nội dung trả lại ô nhập', (
    tester,
  ) async {
    await pumpCanvas(
      tester,
      schedules: [scheduled()],
      onCancel: (_) async => true,
    );
    await tester.tap(find.text('Hủy'));
    await tester.pumpAndSettle();
    expect(composerText(tester), 'làm tiếp');
  });

  testWidgets('bấm hủy khi máy chủ chưa trả lời: ô nhập chưa đổi', (
    tester,
  ) async {
    final never = Completer<bool>();
    await pumpCanvas(
      tester,
      schedules: [scheduled()],
      onCancel: (_) => never.future,
    );
    await tester.tap(find.text('Hủy'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(composerText(tester), isEmpty);
  });
}
