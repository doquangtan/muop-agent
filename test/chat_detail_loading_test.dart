import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

const _loadingText = 'Đang tải lịch sử hội thoại…';
const _failedText =
    'Không tải được lịch sử hội thoại. Chọn lại conversation để thử lại.';

/// Conversation đã có trong danh sách nhưng chưa có bước nào (chi tiết chưa về)
ConversationSession _summaryOnlySession() {
  return ConversationSession(
    id: 'cid-detail-1',
    title: 'Test tải chi tiết',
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
}

Future<void> _pump(
  WidgetTester tester, {
  required bool isDetailLoading,
  required bool detailFailed,
  VoidCallback? onRetrySync,
  bool disableAnimations = false,
}) async {
  tester.view.physicalSize = const Size(1400, 1000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF00897B),
        brightness: Brightness.light,
      ),
      builder: (context, child) => disableAnimations
          ? MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: child!,
            )
          : child!,
      home: Scaffold(
        body: ChatCanvasView(
          session: _summaryOnlySession(),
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
          isDetailLoading: isDetailLoading,
          detailFailed: detailFailed,
          onRetrySync: onRetrySync,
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

/// Chip đang tải nằm NGOÀI `chat-dock-island`, phía trên chatbox, căn giữa theo chiều ngang
/// và gọn hơn chiều rộng chatbox.
void _expectLoadingChipAboveDock(WidgetTester tester) {
  final bannerFinder = find.byKey(const Key('composer-blocked-banner'));
  final dockFinder = find.byKey(const Key('chat-dock-island'));
  expect(bannerFinder, findsOneWidget);
  expect(dockFinder, findsOneWidget);
  expect(find.descendant(of: dockFinder, matching: bannerFinder), findsNothing);

  final bannerRect = tester.getRect(bannerFinder);
  final dockRect = tester.getRect(dockFinder);
  expect(bannerRect.bottom, lessThanOrEqualTo(dockRect.top + 0.5));
  expect((bannerRect.center.dx - dockRect.center.dx).abs(), lessThan(2.0));
  expect(bannerRect.width, lessThan(dockRect.width * 0.6));
}

void main() {
  testWidgets(
    'đang tải chi tiết: hiện spinner, khóa composer với nhãn tại chỗ, không hiện màn chào mừng trống',
    (tester) async {
      await _pump(tester, isDetailLoading: true, detailFailed: false);

      expect(find.text(_loadingText), findsOneWidget);
      expect(find.byType(ThrottledSpinner), findsWidgets);
      expect(find.text(_failedText), findsNothing);
      expect(find.byKey(const Key('composer-blocked')), findsOneWidget);
      expect(find.text('Đang tải hội thoại…'), findsOneWidget);
      expect(find.byKey(const Key('composer-blocked-spinner')), findsOneWidget);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('composer-text-field')))
            .enabled,
        isFalse,
      );
      _expectLoadingChipAboveDock(tester);
    },
  );

  testWidgets(
    'đang tải chi tiết + giảm chuyển động: chip vẫn đúng vị trí, không lỗi',
    (tester) async {
      await _pump(
        tester,
        isDetailLoading: true,
        detailFailed: false,
        disableAnimations: true,
      );

      expect(tester.takeException(), isNull);
      expect(find.text('Đang tải hội thoại…'), findsOneWidget);
      expect(find.byKey(const Key('composer-blocked-spinner')), findsOneWidget);
      _expectLoadingChipAboveDock(tester);
    },
  );

  testWidgets(
    'tải lỗi: hiện thông báo tiếng Việt, tắt spinner tải và cho bấm Thử lại đồng bộ',
    (tester) async {
      var retried = 0;
      await _pump(
        tester,
        isDetailLoading: false,
        detailFailed: true,
        onRetrySync: () => retried++,
      );

      expect(find.text(_failedText), findsOneWidget);
      expect(find.text(_loadingText), findsNothing);
      expect(find.byKey(const Key('composer-blocked')), findsOneWidget);
      expect(find.byKey(const Key('composer-blocked-spinner')), findsNothing);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('composer-text-field')))
            .enabled,
        isFalse,
      );

      final retryBtn = find.byKey(const Key('composer-sync-retry-button'));
      expect(retryBtn, findsOneWidget);
      await tester.tap(retryBtn);
      await tester.pump();
      expect(retried, 1);
    },
  );

  testWidgets(
    'đã tải xong, không lỗi: không còn nhãn đang tải và mở khóa khung chat',
    (tester) async {
      await _pump(tester, isDetailLoading: false, detailFailed: false);

      expect(find.text(_loadingText), findsNothing);
      expect(find.text(_failedText), findsNothing);
      expect(find.byKey(const Key('composer-blocked')), findsNothing);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('composer-text-field')))
            .enabled,
        isTrue,
      );
    },
  );
}
