import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/complete_markdown_doc_view.dart';
import 'package:muop_agent/core/widgets/markdown_table_view.dart';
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
  group('parseMarkdownTableAt', () {
    test('phân tích bảng GFM chuẩn kèm căn lề cột', () {
      final lines = _sampleResponseWithTable.trim().split('\n');
      final table = parseMarkdownTableAt(lines, 2);

      expect(table, isNotNull);
      expect(table!.headers, [
        'Giới hạn',
        'Cấu hình hiện tại',
        'Token bucket tương đương',
        'Tải thực tế cho 100 user',
        'Kết luận',
      ]);
      expect(table.alignments, [
        TextAlign.left,
        TextAlign.center,
        TextAlign.right,
        TextAlign.left,
        TextAlign.left,
      ]);
      expect(table.rows.length, 4);
      expect(table.rows[0][0], 'API / thiết bị');
      expect(table.rows[0][4], '**Dư ~8x**, đủ');
      expect(lines[table.nextIndex], '');
    });

    test('từ chối các dòng có dấu | khi dòng 2 không phải separator', () {
      const lines = [
        '| Không phải bảng | Cột B |',
        '| Dữ liệu thường | Không có dấu gạch |',
      ];
      expect(parseMarkdownTableAt(lines, 0), isNull);
    });

    test('hỗ trợ bảng không có pipe ngoài, escape \\| và inline code chứa |', () {
      const lines = [
        'Tên | Biểu thức | Ghi chú',
        '--- | :---: | ---:',
        r'Pipe escape | a \| b | `x | y`',
        'Thiếu cột | 42',
        'Thừa cột | 1 | 2 | dư',
      ];
      final table = parseMarkdownTableAt(lines, 0);

      expect(table, isNotNull);
      expect(table!.headers, ['Tên', 'Biểu thức', 'Ghi chú']);
      expect(table.alignments, [
        TextAlign.left,
        TextAlign.center,
        TextAlign.right,
      ]);
      expect(table.rows, [
        ['Pipe escape', 'a | b', '`x | y`'],
        ['Thiếu cột', '42', ''],
        ['Thừa cột', '1', '2'],
      ]);
      expect(table.nextIndex, lines.length);
    });
  });

  group('ChatCanvasView markdown table rendering', () {
    testWidgets('bong bóng AI vẽ bảng Table thay vì chuỗi |---|---| trên mobile tối', (
      tester,
    ) async {
      await _pumpChat(
        tester,
        answer: _sampleResponseWithTable,
        brightness: Brightness.dark,
        size: const Size(390, 844),
      );

      // Mặc định thẻ AI thu gọn 5 dòng cuối; bấm mở rộng để xem toàn bộ bảng.
      final expandButton = find.textContaining('Xem toàn bộ');
      if (expandButton.evaluate().isNotEmpty) {
        await tester.tap(expandButton);
        await tester.pump(const Duration(milliseconds: 300));
      }

      expect(find.byKey(const Key('markdown-table-view')), findsOneWidget);
      expect(find.byType(Table), findsOneWidget);
      expect(find.textContaining('|:---|:---:|'), findsNothing);
      expect(find.text('Giới hạn'), findsOneWidget);
      expect(find.text('API / thiết bị'), findsOneWidget);
      expect(find.text('Đề xuất bucket cho API: giữ rate 4 token/s.'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('ô bảng có inline code dài, link file, in đậm và in nghiêng không lỗi intrinsic', (
      tester,
    ) async {
      const richTable = '''
| Mục | Chi tiết |
|---|---|
| Code dài | `this_is_a_very_long_inline_code_identifier_that_exceeds_forty_eight_chars()` |
| Tài liệu | [markdown_table_view.dart](file:///tmp/markdown_table_view.dart) và **quan trọng** *ghi chú* |
''';
      await _pumpChat(
        tester,
        answer: richTable,
        brightness: Brightness.light,
        size: const Size(800, 700),
      );

      expect(find.byKey(const Key('markdown-table-view')), findsOneWidget);
      expect(find.byType(Table), findsOneWidget);
      expect(find.text('markdown_table_view.dart'), findsOneWidget);
      expect(
        find.textContaining('this_is_a_very_long_inline_code_identifier'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });
  });

  group('CompleteMarkdownDocView table reuse', () {
    testWidgets('vẽ header có định dạng inline và badge HTTP method', (tester) async {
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
