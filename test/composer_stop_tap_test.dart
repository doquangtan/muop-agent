import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Khi đang stream, khung nhập bị khóa nhưng nút dừng vẫn phải bấm được.
void main() {
  ConversationSession session() => ConversationSession(
    id: 'cid-stop-1',
    title: 'Stop Test',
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

  testWidgets(
    'đang chạy: khung nhập khóa, nút dừng bấm được và gọi onStopTurn',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      var stopped = 0;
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
              isSending: true,
              activeStream: null,
              onSelectProject: (_) {},
              onSelectAgent: (_) {},
              onSelectModel: (_) {},
              onStartNewConversation: () {},
              onSendMessage: (_, _) {},
              onStopTurn: () => stopped++,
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

      // Khung nhập bị khóa khi đang chạy (chỉ đọc, không tắt: tắt sẽ chặn bấm icon trong khung)
      final field = tester.widget<TextField>(
        find.byKey(const Key('composer-text-field')),
      );
      expect(field.readOnly, isTrue);

      // Nút dừng hiện và bấm được
      final stop = find.byKey(const Key('composer-stop-button'));
      expect(stop, findsOneWidget);
      await tester.tap(stop);
      await tester.pump();
      expect(stopped, 1);
      expect(tester.takeException(), isNull);
    },
  );
}
