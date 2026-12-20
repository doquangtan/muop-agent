import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';

void main() {
  testWidgets(
    'chọn model 2 bậc: bậc 1 chọn CLI (Claude, Agy, Claude - host, Agy - host), bậc 2 chọn model và có thể quay lại',
    (tester) async {
      String selectedModel = 'claude-cli:claude-sonnet-5-5';

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: const Color(0xFF00897B),
            brightness: Brightness.light,
          ),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => ChatCanvasView(
                session: null,
                projects: const <ProjectWorkspace>[],
                selectedProject: null,
                availableAgents: const ['Coordinator'],
                availableModels: const [
                  'claude-cli:claude-sonnet-5-5',
                  'agy:gemini-4-argon-medium',
                  'peer:claude-cli:claude-haiku-5-5-medium',
                  'peer:agy:gemini-4-hydrogen-medium',
                ],
                modelLabels: const {
                  'claude-cli:claude-sonnet-5-5': 'Claude Sonnet 5.5',
                  'agy:gemini-4-argon-medium': 'Gemini 4 Argon (Medium)',
                  'peer:claude-cli:claude-haiku-5-5-medium':
                      'Claude Haiku 5.5 (Medium)',
                  'peer:agy:gemini-4-hydrogen-medium':
                      'Gemini 4 Hydrogen (Medium)',
                },
                quotaScope: quotaScopeFromModel(selectedModel),
                quotaModel: selectedModel,
                quotaReports: const <String, QuotaReport>{},
                selectedAgent: 'Coordinator',
                selectedModel: selectedModel,
                isNewConversationMode: true,
                isSending: false,
                activeStream: null,
                peerHost: 'MacBook.local',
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

      // Mở menu: bậc 1 hiện đủ 4 CLI theo đúng thứ tự tên
      await tester.tap(find.text('Claude Sonnet 5.5'));
      await tester.pumpAndSettle();
      expect(find.text('Claude'), findsOneWidget);
      expect(find.text('Agy'), findsOneWidget);
      expect(find.text('Claude - MacBook.local'), findsOneWidget);
      expect(find.text('Agy - MacBook.local'), findsOneWidget);
      expect(find.text('Gemini 4 Hydrogen'), findsNothing);

      // Bấm chọn Agy -> bậc 2 chỉ hiện model của Agy máy chính
      await tester.tap(find.text('Agy'));
      await tester.pumpAndSettle();
      expect(find.text('Gemini 4 Argon'), findsOneWidget);
      expect(find.text('Gemini 4 Hydrogen'), findsNothing);

      // Bấm quay lại bậc 1 -> chọn Agy - MacBook.local
      await tester.tap(find.byKey(const Key('model-menu-back')));
      await tester.pumpAndSettle();
      expect(find.text('Agy - MacBook.local'), findsOneWidget);

      await tester.tap(find.text('Agy - MacBook.local'));
      await tester.pumpAndSettle();
      expect(find.text('Gemini 4 Hydrogen'), findsOneWidget);

      // Chọn model máy phụ -> đóng menu và cập nhật model đang chọn
      await tester.tap(find.text('Gemini 4 Hydrogen'));
      await tester.pumpAndSettle();
      expect(selectedModel, 'peer:agy:gemini-4-hydrogen-medium');
    },
  );
}
