import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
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

      // Ô nhập vẫn gõ được khi đang chạy (gửi lúc này là gửi chèn)
      final field = tester.widget<TextField>(
        find.byKey(const Key('composer-text-field')),
      );
      expect(field.readOnly, isFalse);

      // Nút dừng nằm bên phải Coordinator (chỉ có icon + spinner đỏ) và bấm được
      final stop = find.byKey(const Key('composer-stop-button'));
      expect(stop, findsOneWidget);
      final stopSpinner = tester.widget<ThrottledSpinner>(
        find.byKey(const Key('task-stop-spinner')),
      );
      final scheme = Theme.of(tester.element(stop)).colorScheme;
      expect(stopSpinner.color, scheme.error);
      await tester.tap(stop);
      await tester.pump();
      expect(stopped, 1);
      // Bấm dừng hẹn một timer 10 giây mở lại nút: chạy hết trước khi kết thúc test
      await tester.pump(const Duration(seconds: 11));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'bấm dừng: khóa nút ngay (tooltip "Đang dừng…"), chỉ icon + spinner đỏ; mở lại sau 10 giây',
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
              isSending: false,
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
      await tester.pump(const Duration(milliseconds: 300));

      final stopFinder = find.byKey(const Key('composer-stop-button'));
      await tester.tap(stopFinder);
      await tester.pump();
      // Không còn chữ "Dừng" / "Đang dừng…" trên nút, chỉ có icon + tooltip, khóa nút (chống bấm đúp)
      expect(find.text('Dừng'), findsNothing);
      expect(find.text('Đang dừng…'), findsNothing);
      final busyBtn = tester.widget<IconButton>(stopFinder);
      expect(busyBtn.tooltip, 'Đang dừng…');
      expect(busyBtn.onPressed, isNull);
      await tester.tap(stopFinder);
      await tester.pump();
      expect(stopped, 1);

      // Lượt không dừng sau 10 giây: nút mở lại để bấm tiếp
      await tester.pump(const Duration(seconds: 11));
      final readyBtn = tester.widget<IconButton>(stopFinder);
      expect(readyBtn.tooltip, 'Dừng');
      expect(readyBtn.onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    },
  );
}
