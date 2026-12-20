import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

void main() {
  testWidgets(
    'conversation máy chính hiện model máy phụ, gợi ý tiếp tục qua bridge và nhãn lượt máy phụ',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 1600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      String selectedModel = 'agy:gemini-4-argon-medium';
      final t0 = DateTime.utc(2026, 12, 5, 1, 0);
      final t1 = DateTime.utc(2026, 12, 5, 1, 1);
      final t2 = DateTime.utc(2026, 12, 5, 1, 2);
      final session = ConversationSession(
        id: 'local-1',
        title: 'Sửa lỗi đăng nhập',
        createdAt: t0,
        updatedAt: t2,
        status: AgentStatus.completed,
        currentPhase: AgentWorkflowPhase.completed,
        steps: [
          AgentStep(
            stepIndex: 0,
            source: 'MODEL',
            type: 'USER_INPUT',
            status: 'DONE',
            createdAt: t0,
            content: 'Kiểm tra lỗi',
            thinking: '',
            toolCalls: const [],
            inputTokens: 10,
            outputTokens: 0,
            cacheReadTokens: 0,
            agentName: 'Coordinator',
            phase: AgentWorkflowPhase.contractDiscovery,
            vietnameseTitle: '',
            vietnameseDetail: '',
          ),
          AgentStep(
            stepIndex: 1,
            source: 'MODEL',
            type: 'PLANNER_RESPONSE',
            status: 'DONE',
            createdAt: t1,
            content: 'Đã kiểm tra xong trên máy phụ.',
            thinking: '',
            toolCalls: const [],
            inputTokens: 20,
            outputTokens: 30,
            cacheReadTokens: 0,
            agentName: 'Coordinator',
            phase: AgentWorkflowPhase.completed,
            vietnameseTitle: '',
            vietnameseDetail: '',
            model: 'peer:claude-sonnet-4-6',
          ),
        ],
        subagentLanes: const [],
        filesTouched: const [],
        commandsRun: const [],
        totalInputTokens: 30,
        totalOutputTokens: 30,
        totalCacheTokens: 0,
        projectName: 'muop-agent',
        projectPath: '/home/john/muop-agent',
        isSimulated: false,
        source: 'agy',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: const Color(0xFF00897B),
            brightness: Brightness.light,
          ),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => ChatCanvasView(
                session: session,
                projects: const <ProjectWorkspace>[],
                selectedProject: null,
                availableAgents: const ['Coordinator'],
                availableModels: const [
                  'agy:gemini-4-argon-medium',
                  'peer:claude-cli:claude-sonnet-4-6-medium',
                ],
                modelLabels: const {
                  'agy:gemini-4-argon-medium': 'Gemini 4 Argon (Medium)',
                  'peer:claude-cli:claude-sonnet-4-6-medium':
                      'Claude Sonnet 4.6 (Medium)',
                },
                quotaScope: 'agy',
                quotaReports: const <String, QuotaReport>{},
                selectedAgent: 'Coordinator',
                selectedModel: selectedModel,
                isNewConversationMode: false,
                isSending: false,
                activeStream: null,
                peerHost: 'MacBook-Pro',
                isPeerSession: false,
                onSelectProject: (_) {},
                onSelectAgent: (_) {},
                onSelectModel: (m) => setState(() => selectedModel = m),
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
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      // Thẻ phản hồi từ máy phụ hiển thị kèm tên máy phụ
      expect(find.textContaining('Claude Sonnet 4.6 · MacBook-Pro'), findsOneWidget);

      // Mở menu chọn model bậc 1: chọn CLI (Agy, Claude - MacBook-Pro)
      await tester.tap(find.text('Gemini 4 Argon'));
      await tester.pumpAndSettle();
      expect(find.text('Agy'), findsOneWidget);
      expect(find.text('Claude - MacBook-Pro'), findsOneWidget);
      expect(find.text('Claude Sonnet 4.6'), findsNothing);

      // Chọn CLI máy phụ → bậc 2 hiện danh sách model của CLI đó
      await tester.tap(find.text('Claude - MacBook-Pro'));
      await tester.pumpAndSettle();
      expect(find.text('Claude Sonnet 4.6'), findsOneWidget);

      // Chọn model máy phụ → gợi ý ô nhập đổi sang tiếp tục qua bridge
      await tester.tap(find.text('Claude Sonnet 4.6'));
      await tester.pumpAndSettle();

      final field = tester.widget<TextField>(
        find.byKey(const Key('composer-text-field')),
      );
      expect(
        field.decoration?.hintText,
        'Tiếp tục với model trên MacBook-Pro...',
      );
    },
  );
}
