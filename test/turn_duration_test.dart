import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/turn_duration.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

AgentStep _step({
  required int index,
  required String type,
  required DateTime at,
  String content = '',
  String status = 'DONE',
  String model = '',
  String modelEffort = '',
}) {
  return AgentStep(
    stepIndex: index,
    source: type == 'USER_INPUT' ? 'USER_EXPLICIT' : 'MODEL',
    type: type,
    status: status,
    createdAt: at,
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
    model: model,
    modelEffort: modelEffort,
  );
}

ConversationSession _session(
  List<AgentStep> steps, {
  AgentStatus status = AgentStatus.completed,
}) {
  return ConversationSession(
    id: 'cid-turn-duration',
    title: 'Test thời gian phản hồi',
    createdAt: DateTime.utc(2026, 12, 18, 19),
    updatedAt: steps.last.createdAt,
    status: status,
    currentPhase: AgentWorkflowPhase.parallelExecution,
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

Future<void> _pumpCanvas(
  WidgetTester tester,
  ConversationSession session,
) async {
  tester.view.physicalSize = const Size(1400, 1000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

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
          availableModels: const ['agy:gemini-test'],
          quotaScope: 'agy',
          quotaReports: const {},
          selectedAgent: 'Coordinator',
          selectedModel: 'agy:gemini-test',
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
  group('turnResponseDuration', () {
    final start = DateTime.utc(2026, 12, 18, 19, 14, 46);

    test('đo từ tin người dùng tới bước muộn nhất của lượt', () {
      final d = turnResponseDuration(
        start: start,
        stepTimes: [
          start.add(const Duration(seconds: 2)),
          start.add(const Duration(seconds: 12)),
          start.add(const Duration(seconds: 7)),
        ],
      );
      expect(d, const Duration(seconds: 12));
    });

    test('thiếu thời điểm bắt đầu hoặc không có bước thì null', () {
      expect(turnResponseDuration(start: null, stepTimes: [start]), isNull);
      expect(turnResponseDuration(start: start, stepTimes: const []), isNull);
    });

    test('bước muộn nhất trước lúc bắt đầu (lệch nguồn) thì null, không hiện số âm', () {
      final d = turnResponseDuration(
        start: start,
        stepTimes: [start.subtract(const Duration(seconds: 5))],
      );
      expect(d, isNull);
    });
  });

  group('formatResponseTimestamp', () {
    test('dạng YY/MM/dd HH:mm:ss theo giờ địa phương, có số 0 đứng đầu', () {
      expect(
        formatResponseTimestamp(DateTime(2026, 12, 19, 14, 31, 5)),
        '26/12/19 14:31:05',
      );
      expect(
        formatResponseTimestamp(DateTime(2026, 1, 2, 0, 3, 9)),
        '26/01/02 00:03:09',
      );
    });
  });

  group('formatTurnDuration', () {
    test('các mốc thời gian đọc được bằng tiếng Việt', () {
      expect(
        formatTurnDuration(const Duration(milliseconds: 400)),
        'dưới 1 giây',
      );
      expect(formatTurnDuration(const Duration(seconds: 1)), '1 giây');
      expect(formatTurnDuration(const Duration(seconds: 59)), '59 giây');
      expect(formatTurnDuration(const Duration(minutes: 2)), '2 phút');
      expect(
        formatTurnDuration(const Duration(minutes: 2, seconds: 5)),
        '2 phút 5 giây',
      );
      expect(formatTurnDuration(const Duration(hours: 1)), '1 giờ');
      expect(
        formatTurnDuration(const Duration(hours: 1, minutes: 3)),
        '1 giờ 3 phút',
      );
    });
  });

  testWidgets('thẻ AI hiện thời gian phản hồi cạnh tên model khi lượt đã xong', (
    tester,
  ) async {
    // Giờ địa phương để chuỗi thời điểm không phụ thuộc múi giờ của máy chạy test
    final t0 = DateTime(2026, 12, 18, 19, 14, 46);
    await _pumpCanvas(
      tester,
      _session([
        _step(
          index: 2,
          type: 'USER_INPUT',
          at: t0,
          content: 'Chỉ trả lời đúng một từ: OK',
        ),
        _step(
          index: 3,
          type: 'PLANNER_RESPONSE',
          at: t0.add(const Duration(seconds: 12)),
          content: 'OK',
          model: 'agy:gemini-test',
        ),
      ]),
    );

    // Nhãn model vẫn hiện (tooltip) để chắc thẻ AI đã dựng, không chỉ thiếu thời gian
    expect(find.byTooltip('agy:gemini-test'), findsOneWidget);
    final expected =
        ' - 12 giây - ${formatResponseTimestamp(t0.add(const Duration(seconds: 12)))}';
    expect(find.byKey(const ValueKey('response_meta_2')), findsOneWidget);
    expect(find.text(expected), findsOneWidget);
    expect(expected.endsWith('26/12/18 19:14:58'), isTrue);
  });

  testWidgets('mỗi phản hồi giữ tên và mức suy luận đã lưu', (tester) async {
    final t0 = DateTime(2026, 12, 18, 19, 14, 46);
    await _pumpCanvas(
      tester,
      _session([
        _step(index: 0, type: 'USER_INPUT', at: t0, content: 'Lượt Codex'),
        _step(
          index: 1,
          type: 'PLANNER_RESPONSE',
          at: t0.add(const Duration(seconds: 4)),
          content: 'Trả lời của Codex',
          model: 'gpt-6.2-sol',
          modelEffort: 'high',
        ),
        _step(
          index: 2,
          type: 'USER_INPUT',
          at: t0.add(const Duration(seconds: 8)),
          content: 'Lượt Claude',
        ),
        _step(
          index: 3,
          type: 'PLANNER_RESPONSE',
          at: t0.add(const Duration(seconds: 12)),
          content: 'Trả lời của Claude',
          model: 'claude-haiku-5-5',
          modelEffort: 'high',
        ),
      ]),
    );
    expect(find.text('GPT 6.2 Sol (High)'), findsOneWidget);
    expect(find.text('Claude Haiku 5.5 (High)'), findsOneWidget);
    expect(find.byTooltip('GPT 6.2 Sol (High)'), findsOneWidget);
  });

  testWidgets('lượt đang chạy (session running) chưa hiện thời gian', (
    tester,
  ) async {
    final t0 = DateTime(2026, 12, 18, 19, 14, 46);
    await _pumpCanvas(
      tester,
      _session([
        _step(index: 2, type: 'USER_INPUT', at: t0, content: 'Làm việc lâu'),
        _step(
          index: 3,
          type: 'PLANNER_RESPONSE',
          at: t0.add(const Duration(seconds: 12)),
          content: 'đang viết',
          status: 'RUNNING',
          model: 'agy:gemini-test',
        ),
      ], status: AgentStatus.running),
    );

    expect(find.byTooltip('agy:gemini-test'), findsOneWidget);
    expect(find.byKey(const ValueKey('response_meta_2')), findsNothing);
  });

  testWidgets('lượt đã xong vẫn hiện thời gian dù còn bước RUNNING cũ (agy)', (
    tester,
  ) async {
    final t0 = DateTime(2026, 12, 18, 19, 14, 46);
    await _pumpCanvas(
      tester,
      _session([
        _step(index: 2, type: 'USER_INPUT', at: t0, content: 'Chạy lệnh nền'),
        _step(
          index: 3,
          type: 'GENERIC',
          at: t0.add(const Duration(seconds: 5)),
          content: 'đang chạy nền',
          status: 'RUNNING',
          model: 'agy:gemini-test',
        ),
        _step(
          index: 4,
          type: 'PLANNER_RESPONSE',
          at: t0.add(const Duration(seconds: 12)),
          content: 'xong',
          model: 'agy:gemini-test',
        ),
      ]),
    );

    expect(find.byKey(const ValueKey('response_meta_2')), findsOneWidget);
  });
}
