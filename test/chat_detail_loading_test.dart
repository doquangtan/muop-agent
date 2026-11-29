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
  testWidgets('đang tải chi tiết: hiện spinner và nhãn, không hiện màn chào mừng trống',
      (tester) async {
    await _pump(tester, isDetailLoading: true, detailFailed: false);

    expect(find.text(_loadingText), findsOneWidget);
    expect(find.byType(ThrottledSpinner), findsWidgets);
    expect(find.text(_failedText), findsNothing);
  });

  testWidgets('tải lỗi: hiện thông báo tiếng Việt, không còn spinner',
      (tester) async {
    await _pump(tester, isDetailLoading: false, detailFailed: true);

    expect(find.text(_failedText), findsOneWidget);
    expect(find.text(_loadingText), findsNothing);
    expect(find.byType(ThrottledSpinner), findsNothing);
  });

  testWidgets('đã tải xong, không lỗi: không còn nhãn đang tải',
      (tester) async {
    await _pump(tester, isDetailLoading: false, detailFailed: false);

    expect(find.text(_loadingText), findsNothing);
    expect(find.text(_failedText), findsNothing);
  });
}
