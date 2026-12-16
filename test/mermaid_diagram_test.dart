import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/complete_markdown_doc_view.dart';
import 'package:muop_agent/core/widgets/mermaid/mermaid_diagram_view.dart';
import 'package:muop_agent/core/widgets/mermaid/mermaid_parser.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

Widget _wrapWithApp(Widget child, {Brightness brightness = Brightness.dark}) {
  return MaterialApp(
    theme: buildAppTheme(
      seedColor: kDefaultThemeSeed,
      brightness: brightness,
    ),
    home: Scaffold(
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: child,
      ),
    ),
  );
}

void main() {
  group('MermaidParser', () {
    test('parses flowchart with shapes, chains, subgraphs, comments and cycles', () {
      const code = '''
---
title: Luồng Xử Lý Đơn Hàng
---
%%{init: {'theme': 'dark'}}%%
flowchart LR
  %% Comment cần bỏ qua
  subgraph Backend [Hệ thống Backend]
    A([Bắt đầu]):::primary --> B{Hợp lệ?}
    B -->|Có| C[(Database)] --> D[[Xuất hóa đơn<br/>PDF]]
    B -- Không --> E[Báo lỗi]
  end
  D -.->|retry| B
''';
      final diagram = MermaidParser.parse(code);

      expect(diagram.type, MermaidDiagramType.flowchart);
      expect(diagram.direction, MermaidDirection.leftRight);
      expect(diagram.title, 'Luồng Xử Lý Đơn Hàng');
      expect(diagram.subgraphs.length, 1);
      expect(diagram.subgraphs.first.title, 'Hệ thống Backend');

      final nodeMap = {for (final n in diagram.nodes) n.id: n};
      expect(nodeMap.keys, containsAll(['A', 'B', 'C', 'D', 'E']));
      expect(nodeMap['A']!.shape, MermaidNodeShape.stadium);
      expect(nodeMap['A']!.label, 'Bắt đầu');
      expect(nodeMap['B']!.shape, MermaidNodeShape.diamond);
      expect(nodeMap['C']!.shape, MermaidNodeShape.database);
      expect(nodeMap['D']!.shape, MermaidNodeShape.subroutine);
      expect(nodeMap['D']!.label, 'Xuất hóa đơn\nPDF');
      expect(nodeMap['E']!.shape, MermaidNodeShape.rect);

      expect(diagram.edges.length, 5);
      expect(
        diagram.edges.any((e) => e.from == 'B' && e.to == 'C' && e.label == 'Có'),
        isTrue,
      );
      expect(
        diagram.edges.any((e) => e.from == 'B' && e.to == 'E' && e.label == 'Không'),
        isTrue,
      );
      expect(
        diagram.edges.any(
          (e) =>
              e.from == 'D' &&
              e.to == 'B' &&
              e.label == 'retry' &&
              e.style == MermaidEdgeStyle.dashed,
        ),
        isTrue,
      );
    });

    test('handles ampersand fan-out/fan-in and quoted arrows safely', () {
      const code = '''
graph TD
  A["Input (A -> B)"] & B[Input 2] ==> C{Merge}
''';
      final diagram = MermaidParser.parse(code);
      expect(diagram.type, MermaidDiagramType.flowchart);
      expect(diagram.nodes.length, 3);
      expect(diagram.edges.length, 2);
      expect(
        diagram.nodes.firstWhere((n) => n.id == 'A').label,
        'Input (A -> B)',
      );
      expect(diagram.edges.every((e) => e.style == MermaidEdgeStyle.thick), isTrue);
    });

    test('parses stateDiagram-v2 splitting [*] into start and end nodes', () {
      const code = '''
stateDiagram-v2
  [*] --> Idle
  Idle --> Running : start
  Running --> [*] : done
''';
      final diagram = MermaidParser.parse(code);
      expect(diagram.type, MermaidDiagramType.state);
      expect(diagram.nodes.any((n) => n.shape == MermaidNodeShape.stateStart), isTrue);
      expect(diagram.nodes.any((n) => n.shape == MermaidNodeShape.stateEnd), isTrue);
      expect(diagram.edges.length, 3);
    });

    test('parses sequenceDiagram with autonumber, notes and alt block', () {
      const code = '''
sequenceDiagram
  autonumber
  participant C as Client
  participant S as Server
  C->>+S: POST /login
  alt Hợp lệ
    S-->>-C: 200 OK
  else Sai mật khẩu
    S--xC: 401 Unauthorized
  end
  Note over C,S: Hoàn tất
''';
      final diagram = MermaidParser.parse(code);
      expect(diagram.type, MermaidDiagramType.sequence);
      expect(diagram.participants.length, 2);
      expect(
        diagram.sequenceItems
            .where((i) => i.kind == MermaidSequenceItemKind.message)
            .length,
        3,
      );
      expect(
        diagram.sequenceItems
            .where((i) => i.kind == MermaidSequenceItemKind.note)
            .length,
        1,
      );
      expect(
        diagram.sequenceItems
            .where((i) => i.kind == MermaidSequenceItemKind.blockStart)
            .length,
        1,
      );
    });

    test('parses classDiagram, erDiagram and pie', () {
      final cls = MermaidParser.parse('''
classDiagram
  class User {
    +String name
    +login()
  }
  Admin --|> User : kế thừa
''');
      expect(cls.type, MermaidDiagramType.classDiagram);
      expect(cls.nodes.length, 2);
      expect(cls.edges.length, 1);

      final er = MermaidParser.parse('''
erDiagram
  USER ||--o{ ORDER : places
  USER {
    int id PK
    string email
  }
''');
      expect(er.type, MermaidDiagramType.erDiagram);
      expect(er.nodes.length, 2);
      expect(er.edges.length, 1);

      final pie = MermaidParser.parse('''
pie showData
  title Phân bổ
  "Flutter" : 65
  "Rust" : 35
''');
      expect(pie.type, MermaidDiagramType.pie);
      expect(pie.pieShowData, isTrue);
      expect(pie.title, 'Phân bổ');
      expect(pie.pieSlices.length, 2);
    });

    test('returns unsupported gracefully for gantt', () {
      final diagram = MermaidParser.parse('''
gantt
  title Lịch trình
  section Dev
  Task 1 :a1, 2026-01-01, 5d
''');
      expect(diagram.type, MermaidDiagramType.unsupported);
      expect(diagram.hasRenderableContent, isFalse);
      expect(diagram.unsupportedKeyword, 'gantt');
    });
  });

  group('MermaidLayoutEngine', () {
    test('lays out cyclic graph and computes subgraph bounds without loops', () {
      final diagram = MermaidParser.parse('''
flowchart TD
  subgraph Core [Xử lý chính]
    A[Bước 1] --> B[Bước 2]
    B --> C[Bước 3]
  end
  C -->|Lặp lại| A
''');

      final layout = MermaidLayoutEngine.computeGraphLayout(
        diagram,
        measureNode: (_) => (width: 120.0, height: 44.0),
      );

      expect(layout.nodeBoxes.length, 3);
      expect(layout.subgraphBoxes.length, 1);
      expect(layout.edgeRoutes.any((r) => r.isBackEdge), isTrue);

      final sg = layout.subgraphBoxes.first;
      for (final box in layout.nodeBoxes.values) {
        expect(box.x >= sg.x, isTrue);
        expect(box.y >= sg.y, isTrue);
        expect(box.right <= sg.x + sg.width, isTrue);
        expect(box.bottom <= sg.y + sg.height, isTrue);
      }
    });
  });

  group('Mermaid widgets', () {
    testWidgets('CompleteMarkdownDocView renders Mermaid graph card and toggles source/fullscreen', (
      tester,
    ) async {
      const md = '''
# Tài liệu kiến trúc

```mermaid
flowchart TD
  Start([Bắt đầu]) --> Check{Kiểm tra}
  Check -->|OK| Done[Hoàn tất]
```
''';

      await tester.pumpWidget(_wrapWithApp(const CompleteMarkdownDocView(markdown: md)));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('mermaid-workflow-card')), findsOneWidget);
      expect(find.text('MERMAID WORKFLOW GRAPH'), findsOneWidget);
      expect(find.text('FLOWCHART TD'), findsOneWidget);
      expect(find.text('(3 nút · 2 nhánh)'), findsOneWidget);
      expect(find.byType(MermaidDiagramCanvas), findsOneWidget);

      // Chuyển sang xem mã nguồn
      await tester.tap(find.text('Mã nguồn'));
      await tester.pumpAndSettle();
      expect(find.byType(MermaidDiagramCanvas), findsNothing);
      expect(find.textContaining('Start([Bắt đầu])'), findsOneWidget);

      // Chuyển lại chế độ sơ đồ
      await tester.tap(find.text('Sơ đồ'));
      await tester.pumpAndSettle();
      expect(find.byType(MermaidDiagramCanvas), findsOneWidget);

      // Mở xem toàn màn hình
      await tester.tap(find.byTooltip('Mở rộng sơ đồ'));
      await tester.pumpAndSettle();
      expect(find.byType(InteractiveViewer), findsOneWidget);
      expect(find.byTooltip('Đóng'), findsOneWidget);

      await tester.tap(find.byTooltip('Đóng'));
      await tester.pumpAndSettle();
      expect(find.byType(InteractiveViewer), findsNothing);
    });

    testWidgets('supports tilde fence and light theme, plus unsupported fallback', (
      tester,
    ) async {
      const md = '''
~~~mermaid
sequenceDiagram
  User->>Server: Ping
  Server-->>User: Pong
~~~

```mermaid
gantt
  title Roadmap
```
''';

      await tester.pumpWidget(
        _wrapWithApp(
          const CompleteMarkdownDocView(markdown: md),
          brightness: Brightness.light,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('mermaid-workflow-card')), findsNWidgets(2));
      expect(find.text('SEQUENCE DIAGRAM'), findsOneWidget);
      expect(find.textContaining('Chưa hỗ trợ vẽ dạng "gantt"'), findsOneWidget);
    });

    testWidgets('ChatCanvasView renders Mermaid block inside AI response', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(960, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final session = ConversationSession(
        id: 'cid-mermaid-chat',
        title: 'Mermaid Chat',
        createdAt: DateTime(2026, 12, 15, 23),
        updatedAt: DateTime(2026, 12, 15, 23),
        status: AgentStatus.completed,
        currentPhase: AgentWorkflowPhase.completed,
        steps: [
          AgentStep(
            stepIndex: 0,
            source: 'USER_EXPLICIT',
            type: 'USER_INPUT',
            status: 'DONE',
            createdAt: DateTime(2026, 12, 15, 23, 0, 1),
            content: 'Vẽ sơ đồ quy trình',
            thinking: '',
            toolCalls: const [],
            inputTokens: 0,
            outputTokens: 0,
            cacheReadTokens: 0,
            agentName: 'user',
            phase: AgentWorkflowPhase.completed,
            vietnameseTitle: 'Người dùng',
            vietnameseDetail: '',
          ),
          AgentStep(
            stepIndex: 1,
            source: 'MODEL',
            type: 'PLANNER_RESPONSE',
            status: 'DONE',
            createdAt: DateTime(2026, 12, 15, 23, 0, 2),
            content: '```mermaid \r\nflowchart LR\r\n  A[Client] --> B[Server]\r\n```',
            thinking: '',
            toolCalls: const [],
            inputTokens: 0,
            outputTokens: 0,
            cacheReadTokens: 0,
            agentName: 'Coordinator',
            phase: AgentWorkflowPhase.completed,
            vietnameseTitle: 'Hoàn tất',
            vietnameseDetail: '',
          ),
        ],
        subagentLanes: const [],
        filesTouched: const [],
        commandsRun: const [],
        totalInputTokens: 0,
        totalOutputTokens: 0,
        totalCacheTokens: 0,
        source: 'agy',
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: kDefaultThemeSeed,
            brightness: Brightness.dark,
          ),
          home: Scaffold(
            body: ChatCanvasView(
              session: session,
              projects: const <ProjectWorkspace>[],
              selectedProject: null,
              availableAgents: const ['Coordinator'],
              availableModels: const ['agy:default'],
              quotaScope: 'agy',
              quotaReports: const {},
              selectedAgent: 'Coordinator',
              selectedModel: 'agy:default',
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
              onLoadOlderHistory: () async => false,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.byKey(const Key('mermaid-workflow-card')), findsOneWidget);
      expect(find.text('MERMAID WORKFLOW GRAPH'), findsOneWidget);
      expect(find.text('FLOWCHART LR'), findsOneWidget);
      expect(find.byType(MermaidDiagramCanvas), findsOneWidget);
    });
  });
}
