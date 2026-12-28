import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/turn_actions.dart';
import 'package:muop_agent/features/chat/presentation/turn_action_presenter.dart';
import 'package:muop_agent/features/chat/presentation/turn_actions_view.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/subagents/presentation/agent_step_detail_sheet.dart';

AgentStep _step({
  required int index,
  String provider = 'claude-cli',
  String model = 'claude-sonnet-5-5',
  String content = '',
  String thinking = '',
  List<ToolCallInfo> toolCalls = const [],
}) {
  return AgentStep(
    stepIndex: index,
    source: 'MODEL',
    type: 'PLANNER_RESPONSE',
    status: 'DONE',
    createdAt: DateTime(2026, 12, 28, 17, 50, index % 60),
    content: content,
    thinking: thinking,
    toolCalls: toolCalls,
    inputTokens: 120,
    outputTokens: 80,
    cacheReadTokens: 0,
    agentName: 'Coordinator',
    phase: AgentWorkflowPhase.parallelExecution,
    vietnameseTitle: 'Bước $index',
    vietnameseDetail: '',
    provider: provider,
    model: model,
  );
}

Widget _wrap(Widget child, {Size size = const Size(390, 844)}) {
  return MaterialApp(
    theme: buildAppTheme(
      seedColor: kDefaultThemeSeed,
      brightness: Brightness.dark,
    ),
    home: MediaQuery(
      data: MediaQueryData(size: size),
      child: child,
    ),
  );
}

List<TurnAction> _sampleMultiProviderActions() {
  return buildTurnActions([
    _step(
      index: 1,
      provider: 'claude-cli',
      model: 'claude-sonnet-5-5',
      thinking: 'Kiểm tra trạng thái git trước khi sửa.',
    ),
    _step(
      index: 2,
      provider: 'claude-cli',
      model: 'claude-sonnet-5-5',
      toolCalls: const [
        ToolCallInfo(
          name: 'Bash',
          args: {
            'command': 'git status --short',
            'description': 'Xem nhanh thay đổi git',
          },
          summaryLabel: 'Bash: git status --short',
          repoTag: '',
        ),
        ToolCallInfo(
          name: 'Read',
          args: {'file_path': '/work/muop-agent/lib/main.dart'},
          summaryLabel: 'Read: /work/muop-agent/lib/main.dart',
          targetPath: '/work/muop-agent/lib/main.dart',
          repoTag: '',
        ),
        ToolCallInfo(
          name: 'mcp__muop-agent__verify_start',
          args: {'target': 'flutter'},
          summaryLabel: 'verify_start',
          repoTag: '',
        ),
      ],
    ),
    _step(
      index: 3,
      provider: 'agy',
      model: 'gemini-3-1-pro',
      toolCalls: const [
        ToolCallInfo(
          name: 'edit_file',
          args: {'Path': '/work/muop-agent/lib/app.dart'},
          summaryLabel: 'Chỉnh sửa tệp app.dart',
          targetPath: '/work/muop-agent/lib/app.dart',
          repoTag: '',
        ),
      ],
    ),
    _step(
      index: 4,
      provider: 'codex-cli',
      model: 'gpt-6.2-sol',
      toolCalls: const [
        ToolCallInfo(
          name: 'exec_command',
          args: {'cmd': 'flutter test'},
          summaryLabel: 'exec_command: flutter test',
          repoTag: '',
        ),
      ],
    ),
    _step(
      index: 5,
      provider: 'claude-cli',
      model: 'claude-sonnet-5-5',
      content: 'Đã hoàn tất kiểm tra tất cả bài test.',
    ),
  ]);
}

void main() {
  testWidgets(
    'Mobile (width < 760) push TurnActionsScreen và AgentStepDetailScreen thay vì modal',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final actions = _sampleMultiProviderActions();
      await tester.pumpWidget(
        _wrap(
          Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: FilledButton(
                  onPressed: () => showTurnActionsView(
                    context,
                    actions: actions,
                    modelLabel: resolveTurnModelLabel(
                      actions.map((a) => a.step),
                    ),
                    inputTokens: 1200,
                    outputTokens: 450,
                    onTapAction: (a) => showAgentStepDetailSheet(context, a),
                  ),
                  child: const Text('Mở Actions'),
                ),
              ),
            ),
          ),
          size: const Size(390, 844),
        ),
      );

      await tester.tap(find.text('Mở Actions'));
      await tester.pumpAndSettle();

      // Phải là trang push riêng, không phải Dialog
      expect(find.byKey(const Key('turn-actions-screen')), findsOneWidget);
      expect(find.byType(Dialog), findsNothing);
      expect(find.text('Actions của phản hồi'), findsOneWidget);
      expect(find.text('7 actions'), findsOneWidget);

      // Chuẩn hóa cùng 1 UI cho Claude, Agy và Codex (không lặp tiền tố "Bash: " hay "Read: ")
      expect(find.text('git status --short'), findsOneWidget);
      expect(find.text('Bash: git status --short'), findsNothing);
      expect(find.text('main.dart'), findsOneWidget);
      expect(find.text('Read: /work/muop-agent/lib/main.dart'), findsNothing);
      expect(find.text('verify_start'), findsOneWidget);

      // Bấm 1 action trên mobile -> push trang chi tiết riêng (không BottomSheet/Dialog)
      await tester.tap(find.text('git status --short'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('agent-step-detail-screen')), findsOneWidget);
      expect(find.byType(Dialog), findsNothing);
      expect(find.text('Bước #2 • Bash'), findsOneWidget);
      expect(find.text('command: git status --short'), findsOneWidget);

      // Quay lại từ chi tiết -> về lại TurnActionsScreen
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('turn-actions-screen')), findsOneWidget);
      expect(find.byKey(const Key('agent-step-detail-screen')), findsNothing);

      // Quay lại từ TurnActionsScreen -> về màn gọi
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('Mở Actions'), findsOneWidget);
    },
  );

  testWidgets(
    'Desktop (width >= 760) mở Dialog căn giữa dùng chung TurnActionsView',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final actions = _sampleMultiProviderActions();
      await tester.pumpWidget(
        _wrap(
          Scaffold(
            body: Builder(
              builder: (context) => Center(
                child: FilledButton(
                  onPressed: () => showTurnActionsView(
                    context,
                    actions: actions,
                    modelLabel: 'Claude · Sonnet 5.5',
                    onTapAction: (a) => showAgentStepDetailSheet(context, a),
                  ),
                  child: const Text('Mở Actions'),
                ),
              ),
            ),
          ),
          size: const Size(1280, 800),
        ),
      );

      await tester.tap(find.text('Mở Actions'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('turn-actions-dialog')), findsOneWidget);
      expect(find.byKey(const Key('turn-actions-screen')), findsNothing);
      expect(find.text('Actions của phản hồi'), findsOneWidget);

      // Bấm 1 action trên desktop -> mở detail dialog cùng phong cách
      await tester.tap(find.text('git status --short'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('agent-step-detail-dialog')), findsOneWidget);
      expect(find.text('Bước #2 • Bash'), findsOneWidget);
    },
  );

  testWidgets(
    'Lọc theo loại, tìm kiếm, đảo thứ tự và xóa bộ lọc trên TurnActionsView',
    (tester) async {
      final actions = _sampleMultiProviderActions();
      String? downloaded;
      await tester.pumpWidget(
        _wrap(
          Scaffold(
            body: TurnActionsView(
              actions: actions,
              onTapAction: (_) {},
              onDownloadFile: (p) => downloaded = p,
            ),
          ),
          size: const Size(420, 844),
        ),
      );

      // Hiện đầy đủ chip lọc
      expect(find.text('Tất cả (7)'), findsOneWidget);
      expect(find.text('Công cụ (5)'), findsOneWidget);
      expect(find.text('Suy nghĩ (1)'), findsOneWidget);
      expect(find.text('Phản hồi (1)'), findsOneWidget);

      // Lọc theo Suy nghĩ
      await tester.tap(find.text('Suy nghĩ (1)'));
      await tester.pumpAndSettle();
      expect(find.text('Kiểm tra trạng thái git trước khi sửa.'), findsOneWidget);
      expect(find.text('git status --short'), findsNothing);

      // Về Tất cả và tìm kiếm từ khóa thuộc Codex
      await tester.tap(find.text('Tất cả (7)'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('turn-actions-search')),
        'flutter',
      );
      await tester.pumpAndSettle();
      expect(find.text('flutter test'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('turn-action-4-tool-exec_command')),
        findsOneWidget,
      );
      expect(find.text('git status --short'), findsNothing);

      // Tìm không có kết quả -> hiện trạng thái rỗng tiếng Việt và nút Xóa bộ lọc
      await tester.enterText(
        find.byKey(const Key('turn-actions-search')),
        'khong-ton-tai-xyz',
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Không có hành động nào khớp bộ lọc đang chọn.'),
        findsOneWidget,
      );
      await tester.tap(find.text('Xóa bộ lọc'));
      await tester.pumpAndSettle();
      expect(find.text('git status --short'), findsOneWidget);

      // Đảo thứ tự Từ đầu -> Mới nhất
      expect(find.text('Từ đầu'), findsOneWidget);
      await tester.tap(find.byKey(const Key('turn-actions-order-toggle')));
      await tester.pumpAndSettle();
      expect(find.text('Mới nhất'), findsOneWidget);

      // Nút tải tệp trên mục Read của Claude hoạt động
      await tester.tap(find.byIcon(Icons.download_rounded).first);
      await tester.pump();
      expect(downloaded, isNotNull);
      expect(downloaded, startsWith('/work/muop-agent/lib/'));
    },
  );
}
