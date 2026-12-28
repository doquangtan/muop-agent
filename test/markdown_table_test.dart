import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/app_markdown_view.dart';
import 'package:muop_agent/core/widgets/complete_markdown_doc_view.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

const _sampleResponseWithTable = '''
## 1. Kết quả kiểm tra

| Giới hạn | Cấu hình hiện tại | Token bucket tương đương | Tải thực tế cho 100 user | Kết luận |
|:---|:---:|---:|---|---|
| API / thiết bị | 240 req/phút | rate = 4 token/s, capacity = 240 | Đỉnh ≈ 30 req/phút/user | **Dư ~8x**, đủ |
| WS / thiết bị | 6 | — (đếm đồng thời) | Tối đa 6 | Đủ |
| Yamux / node | 128 luồng | — | 1 node/user dùng tối đa 8 luồng (6%) | Đủ. Chỉ nghẽn nếu nhiều user chia sẻ chung 1 node (16 thiết bị full tải là hết) |
| DB pool | 20 kết nối | — | Little's law: L = λ·W ≈ 0.1 đến 0.75 | Dư nhiều |

Đề xuất bucket cho API: giữ rate 4 token/s.
''';

AgentStep _step({
  required int index,
  required String type,
  required String content,
}) {
  return AgentStep(
    stepIndex: index,
    source: type == 'USER_INPUT' ? 'USER_EXPLICIT' : 'MODEL',
    type: type,
    status: 'DONE',
    createdAt: DateTime(2026, 12, 21, 22, 0, index),
    content: content,
    thinking: '',
    toolCalls: const [],
    inputTokens: 0,
    outputTokens: 0,
    cacheReadTokens: 0,
    agentName: 'Coordinator',
    phase: AgentWorkflowPhase.contractDiscovery,
    vietnameseTitle: 'Trả lời',
    vietnameseDetail: '',
  );
}

ConversationSession _session(List<AgentStep> steps) {
  return ConversationSession(
    id: 'cid-table-1',
    title: 'Tính toán băng thông',
    createdAt: DateTime(2026, 12, 21, 21),
    updatedAt: DateTime(2026, 12, 21, 22),
    status: AgentStatus.completed,
    currentPhase: AgentWorkflowPhase.contractDiscovery,
    steps: steps,
    subagentLanes: const [],
    filesTouched: const [],
    commandsRun: const [],
    totalInputTokens: 0,
    totalOutputTokens: 0,
    totalCacheTokens: 0,
    source: 'agy',
  );
}

Future<void> _pumpChat(
  WidgetTester tester, {
  required String answer,
  required Brightness brightness,
  Size size = const Size(390, 844),
  void Function(String path, dynamic change)? onInspectFileChange,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: kDefaultThemeSeed,
        brightness: brightness,
      ),
      home: Scaffold(
        body: ChatCanvasView(
          session: _session([
            _step(index: 0, type: 'USER_INPUT', content: 'Kiểm tra giới hạn'),
            _step(index: 1, type: 'PLANNER_RESPONSE', content: answer),
          ]),
          projects: const <ProjectWorkspace>[],
          selectedProject: null,
          availableAgents: const ['Coordinator'],
          availableModels: const ['claude-haiku-5-5'],
          quotaScope: 'claude',
          quotaReports: const {},
          selectedAgent: 'Coordinator',
          selectedModel: 'claude-haiku-5-5',
          isNewConversationMode: false,
          isSending: false,
          activeStream: null,
          onSelectProject: (_) {},
          onSelectAgent: (_) {},
          onSelectModel: (_) {},
          onStartNewConversation: () {},
          onSendMessage: (_, _) {},
          onStopTurn: () {},
          onOpenFileBrowser: () {},
          onOpenChangesTab: () {},
          onInspectFileChange: (path, change) =>
              onInspectFileChange?.call(path, change),
          onDownloadFile: (_) {},
          onOpenDownloadedFile: (_) {},
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  group('AppMarkdownView (flutter_markdown_plus)', () {
    testWidgets(
      'render GFM: heading, alert, checkbox, code block và link callback',
      (tester) async {
        String? tappedUrl;
        String? tappedLabel;
        const md = '''
# Tổng quan

> [!WARNING]
> Nhớ kiểm tra lại **token** trước khi phát hành.

- [x] Hoàn tất API
- [ ] Cập nhật tài liệu

Xem [main.dart](file:///tmp/main.dart) và chạy:

```bash
flutter test
```
''';
        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(
              seedColor: kDefaultThemeSeed,
              brightness: Brightness.dark,
            ),
            home: Scaffold(
              body: SingleChildScrollView(
                child: AppMarkdownView(
                  data: md,
                  canRunCode: (lang, _) => lang == 'bash',
                  onRunCode: (_) {},
                  onLinkTap: (url, label) {
                    tappedUrl = url;
                    tappedLabel = label;
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(MarkdownBody), findsOneWidget);
        expect(find.text('Tổng quan'), findsOneWidget);
        expect(find.text('Warning'), findsOneWidget);
        expect(find.byIcon(Icons.check_box_rounded), findsOneWidget);
        expect(
          find.byIcon(Icons.check_box_outline_blank_rounded),
          findsOneWidget,
        );
        expect(find.text('bash'), findsOneWidget);
        expect(find.text('Run'), findsOneWidget);
        expect(find.text('Copy'), findsOneWidget);
        expect(find.text('flutter test'), findsOneWidget);
        expect(tappedUrl, isNull);
        expect(tappedLabel, isNull);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('ChatCanvasView markdown table rendering', () {
    testWidgets(
      'bong bóng AI vẽ bảng Table bằng flutter_markdown_plus trên mobile tối',
      (tester) async {
        await _pumpChat(
          tester,
          answer: _sampleResponseWithTable,
          brightness: Brightness.dark,
          size: const Size(390, 844),
        );

        final expandButton = find.textContaining('Xem toàn bộ');
        if (expandButton.evaluate().isNotEmpty) {
          await tester.tap(expandButton);
          await tester.pump(const Duration(milliseconds: 300));
        }

        expect(find.byType(MarkdownBody), findsWidgets);
        expect(find.byKey(const Key('markdown-table-view')), findsOneWidget);
        expect(find.byType(Table), findsOneWidget);
        expect(find.textContaining('|:---|:---:|'), findsNothing);
        expect(find.text('Giới hạn'), findsOneWidget);
        expect(find.text('API / thiết bị'), findsOneWidget);
        expect(
          find.text('Đề xuất bucket cho API: giữ rate 4 token/s.'),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'ô bảng có inline code dài, link file, in đậm và in nghiêng không lỗi intrinsic',
      (tester) async {
        const richTable = '''
| Mục | Chi tiết |
|---|---|
| Code dài | `this_is_a_very_long_inline_code_identifier_that_exceeds_forty_eight_chars()` |
| Tài liệu | [app_markdown_view.dart](file:///tmp/app_markdown_view.dart) và **quan trọng** *ghi chú* |
''';
        await _pumpChat(
          tester,
          answer: richTable,
          brightness: Brightness.light,
          size: const Size(800, 700),
        );

        expect(find.byKey(const Key('markdown-table-view')), findsOneWidget);
        expect(find.byType(Table), findsOneWidget);
        expect(find.textContaining('app_markdown_view.dart'), findsOneWidget);
        expect(
          find.textContaining('this_is_a_very_long_inline_code_identifier'),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('CompleteMarkdownDocView table reuse', () {
    testWidgets('vẽ bảng GFM bằng flutter_markdown_plus', (tester) async {
      const doc = '''
| **Method** | `Endpoint` |
|---|---|
| `GET` | /api/health |
| `POST` | /api/chat/send |
''';
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: kDefaultThemeSeed,
            brightness: Brightness.dark,
          ),
          home: const Scaffold(
            body: SingleChildScrollView(
              child: CompleteMarkdownDocView(markdown: doc, isMobile: true),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(MarkdownBody), findsOneWidget);
      expect(find.byKey(const Key('markdown-table-view')), findsOneWidget);
      expect(find.byType(Table), findsOneWidget);
      expect(find.text('Method'), findsOneWidget);
      expect(find.text('Endpoint'), findsOneWidget);
      expect(find.text('GET'), findsOneWidget);
      expect(find.text('POST'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
