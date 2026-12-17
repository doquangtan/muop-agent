import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Đang stream: ô nhập gõ được, nút gửi gửi chèn vào lượt đang chạy (không chờ lượt xong).
void main() {
  ConversationSession session() => ConversationSession(
    id: 'cid-steer-1',
    title: 'Steer',
    createdAt: DateTime(2026, 12, 17, 8),
    updatedAt: DateTime(2026, 12, 17, 9),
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

  Future<List<String>> pumpRunning(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    final sent = <String>[];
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
            activeStream: null,
            onSelectProject: (_) {},
            onSelectAgent: (_) {},
            onSelectModel: (_) {},
            onStartNewConversation: () {},
            onSendMessage: (text, _) => sent.add(text),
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
    return sent;
  }

  testWidgets('đang chạy: gõ và bấm gửi thì gửi chèn, ô nhập được xóa', (
    tester,
  ) async {
    final sent = await pumpRunning(tester);
    final field = find.byKey(const Key('composer-text-field'));

    await tester.enterText(field, 'Bổ sung: thêm ý A.1');
    await tester.pump();
    await tester.tap(find.byKey(const Key('composer-send-button')));
    await tester.pump();
    // Cuộn xuống đáy sau khi gửi có timer 100 ms: chạy hết trước khi kết thúc test
    await tester.pump(const Duration(milliseconds: 200));

    expect(sent, ['Bổ sung: thêm ý A.1']);
    expect(
      tester.widget<TextField>(field).controller!.text,
      isEmpty,
      reason: 'tin đã gửi thì xóa khỏi ô nhập',
    );
    // Vòng quay vẫn hiện quanh nút gửi khi đang stream
    expect(find.byKey(const Key('composer-send-spinner')), findsOneWidget);
    expect(find.byType(ThrottledSpinner), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('đang chạy: gợi ý ô nhập nói rõ là chèn vào lượt đang chạy', (
    tester,
  ) async {
    await pumpRunning(tester);
    expect(find.text('Nhắn thêm để chèn vào lượt đang chạy…'), findsOneWidget);
  });
}
