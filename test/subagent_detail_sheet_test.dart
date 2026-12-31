import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/subagents/data/subagent_repository.dart';
import 'package:muop_agent/features/subagents/domain/subagent_detail_models.dart';
import 'package:muop_agent/features/subagents/domain/subagent_model_parser.dart';
import 'package:muop_agent/features/subagents/presentation/agent_step_detail_sheet.dart';
import 'package:muop_agent/features/subagents/presentation/subagent_actions_tab.dart';
import 'package:muop_agent/features/subagents/presentation/subagent_detail_sheet.dart';
import 'package:muop_agent/features/subagents/presentation/subagent_detail_view.dart';

class _FakeSubagentRepo extends SubagentRepository {
  _FakeSubagentRepo({this.detailToReturn, this.cancelCompleter});

  SubagentDetail? detailToReturn;
  Completer<String?>? cancelCompleter;
  int fetchCalls = 0;
  final List<String> cancelledTaskIds = [];

  @override
  Future<SubagentDetailFetchResult> fetchDetail(
    String serverAddress, {
    String taskId = '',
    String childId = '',
    String parentId = '',
    String laneId = '',
    String planId = '',
    String planTaskId = '',
  }) async {
    fetchCalls += 1;
    if (detailToReturn != null) {
      return SubagentDetailFetchResult(ok: true, detail: detailToReturn);
    }
    return const SubagentDetailFetchResult(ok: false, error: 'not found');
  }

  @override
  Future<String?> cancelTask(String serverAddress, String taskId) async {
    cancelledTaskIds.add(taskId);
    if (cancelCompleter != null) {
      return cancelCompleter!.future;
    }
    return null;
  }
}

SubagentDetail _sampleDetail({
  AgentStatus status = AgentStatus.running,
  String assignedModel = 'codex:gpt-6.2-sol-high',
  String prompt = 'Kiểm tra và cô lập toàn bộ server thử cho PM mode.',
  SubagentLiveState? live,
}) {
  final now = DateTime.now().subtract(const Duration(seconds: 42));
  return SubagentDetail(
    id: 'child-conv-1',
    taskId: 'dt-1',
    childConversationId: 'child-conv-1',
    parentId: 'root-1',
    rootConversationId: 'root-1',
    name: 'T1 · Công tắc cô lập server thử',
    role: 'backend',
    targetRepo: 'muop-agent',
    status: status,
    isDelegated: true,
    depth: 1,
    provider: 'codex-cli',
    assignedModel: assignedModel,
    reasoningEffort: 'high',
    prompt: prompt,
    currentActionText: 'Chạy lệnh: cargo test',
    currentToolName: 'exec_command',
    startedAt: now,
    updatedAt: DateTime.now(),
    totalInputTokens: 9200,
    totalOutputTokens: 3200,
    totalCacheTokens: 4100,
    contextTokens: 8400,
    totalSteps: 3,
    steps: [
      AgentStep(
        stepIndex: 0,
        source: 'USER_EXPLICIT',
        type: 'USER_INPUT',
        status: 'DONE',
        createdAt: now,
        content: prompt,
        thinking: '',
        toolCalls: const [],
        inputTokens: 0,
        outputTokens: 0,
        cacheReadTokens: 0,
        agentName: 'user',
        phase: AgentWorkflowPhase.completed,
        vietnameseTitle: 'Yêu cầu của người dùng',
        vietnameseDetail: '',
      ),
      AgentStep(
        stepIndex: 1,
        source: 'MODEL',
        type: 'PLANNER_RESPONSE',
        status: 'DONE',
        createdAt: now.add(const Duration(seconds: 5)),
        content: '',
        thinking:
            'Cần kiểm tra file server/src/infra/isolation.rs trước khi sửa.',
        toolCalls: const [],
        inputTokens: 0,
        outputTokens: 0,
        cacheReadTokens: 0,
        agentName: 'Coordinator',
        phase: AgentWorkflowPhase.completed,
        vietnameseTitle: 'Suy luận',
        vietnameseDetail: 'Cần kiểm tra file isolation.rs',
        model: 'gpt-6.2-sol',
        provider: 'codex-cli',
      ),
      AgentStep(
        stepIndex: 2,
        source: 'MODEL',
        type: 'PLANNER_RESPONSE',
        status: 'DONE',
        createdAt: now.add(const Duration(seconds: 15)),
        content: '',
        thinking: '',
        toolCalls: const [
          ToolCallInfo(
            name: 'apply_patch',
            args: {'input': '*** Update File: server/src/infra/isolation.rs'},
            summaryLabel: 'Sửa 1 file: isolation.rs',
            targetPath: '/work/muop-agent/server/src/infra/isolation.rs',
            repoTag: 'muop-agent',
            resultBrief: 'Patched cleanly',
          ),
        ],
        inputTokens: 0,
        outputTokens: 0,
        cacheReadTokens: 0,
        agentName: 'Coordinator',
        phase: AgentWorkflowPhase.completed,
        vietnameseTitle: 'Sửa tệp',
        vietnameseDetail: 'Sửa 1 file: isolation.rs',
        model: 'gpt-6.2-sol',
        provider: 'codex-cli',
      ),
    ],
    filesTouched: [
      FileTouchRecord(
        path: '/work/muop-agent/server/src/infra/isolation.rs',
        action: 'EDIT',
        repo: 'muop-agent',
        agentName: 'T1',
        stepIndex: 2,
        timestamp: now.add(const Duration(seconds: 15)),
        addedLines: 45,
        removedLines: 12,
        diffPreview: '+pub fn is_isolated() -> bool { true }',
      ),
    ],
    live: live,
    pmContext: const SubagentPmContext(
      planId: 'plan-1',
      planTaskId: 'T1',
      planStatus: 'executing',
      wave: 0,
      estimatedComplexity: 'medium',
      scopeFiles: ['server/src/infra/isolation.rs', 'server/src/main.rs'],
      dependsOn: ['T0'],
      acceptanceCriteria: ['cargo test sạch 100%'],
      retriesUsed: 1,
    ),
  );
}

void main() {
  testWidgets('Actions subagent gộp kết quả agy vào công cụ đã gọi', (
    tester,
  ) async {
    final sample = _sampleDetail();
    final call = sample.steps.last.copyWith(
      toolCalls: const [
        ToolCallInfo(
          name: 'read_file',
          args: {'Path': 'lib/main.dart'},
          summaryLabel: 'main.dart',
          repoTag: '',
          toolUseId: 'agy:child:2',
          resultBrief: 'Bản tóm tắt',
        ),
      ],
    );
    final result = call.copyWith(
      stepIndex: 3,
      type: 'GENERIC',
      toolCalls: const [],
      content: 'void main() {}',
      agyResult: const AgyToolResult(toolUseId: 'agy:child:2', duration: '1s'),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => SubagentActionsTab(
              detail: sample.copyWith(steps: [call, result]),
              onTapAction: (action) =>
                  showAgentStepDetailSheet(context, action),
            ),
          ),
        ),
      ),
    );
    expect(find.text('Tất cả (1)'), findsOneWidget);
    await tester.tap(find.text('Công cụ (1)'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Kết quả #'), findsNothing);
    expect(find.textContaining('Bản tóm tắt'), findsNothing);
    expect(find.text(result.content), findsNothing);
    await tester.tap(find.text('main.dart'));
    await tester.pumpAndSettle();
    expect(find.text('Bước #2 • read_file'), findsOneWidget);
    expect(find.text('Kết quả #3'), findsOneWidget);
    expect(find.text(result.content), findsOneWidget);
  });

  group('Subagent model & status parsing', () {
    test(
      'parseSubagentModelInfo tách đúng provider, model và mức suy nghĩ',
      () {
        final codex = parseSubagentModelInfo(
          rawModel: 'codex:gpt-6.2-sol-high',
        );
        expect(codex.providerLabel, 'Codex');
        expect(codex.modelName, 'GPT 6.2 Sol');
        expect(codex.effortKey, 'high');
        expect(codex.effortLabel, 'Cao (High)');

        final claude = parseSubagentModelInfo(
          rawModel: 'claude-cli:claude-opus-4-6-max',
        );
        expect(claude.providerLabel, 'Claude');
        expect(claude.effortKey, 'max');
        expect(claude.effortLabel, 'Tối đa (Max)');

        final explicit = parseSubagentModelInfo(
          rawModel: 'codex:gpt-6.2-sol',
          explicitEffort: 'xhigh',
        );
        expect(explicit.effortKey, 'xhigh');
        expect(explicit.effortLabel, 'Rất cao (XHigh)');
      },
    );

    test(
      'AgentStatus.fromName ánh xạ đúng failed, cancelled, blocked, queued',
      () {
        expect(AgentStatus.fromName('failed'), AgentStatus.error);
        expect(AgentStatus.fromName('cancelled'), AgentStatus.cancelled);
        expect(AgentStatus.fromName('blocked'), AgentStatus.blocked);
        expect(AgentStatus.fromName('queued'), AgentStatus.waiting);
        expect(AgentStatus.fromName('planned'), AgentStatus.waiting);
      },
    );
  });

  group('chip CLI (tài khoản) của model', () {
    test('parseSubagentModelInfo tách tài khoản sandbox, Main thì null', () {
      expect(
        parseSubagentModelInfo(rawModel: 'agy:gemini-4-carbon-high').accountId,
        isNull,
      );
      expect(
        parseSubagentModelInfo(
          rawModel: 'agy:gemini-4-carbon-high@sb-736e274708b3',
        ).accountId,
        'sb-736e274708b3',
      );
      expect(
        parseSubagentModelInfo(
          rawModel: 'claude-cli:claude-sonnet-5-5-high@sb-1',
        ).accountId,
        'sb-1',
      );
      expect(
        parseSubagentModelInfo(rawModel: 'codex:gpt-6.2-sol-high@main')
            .accountId,
        isNull,
      );
    });

    Future<void> pumpChip(
      WidgetTester tester,
      String model, {
      Map<String, String> labels = const {},
    }) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final detail = _sampleDetail(assignedModel: model);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SubagentDetailView(
              source: SubagentDetailSource(
                initial: detail,
                parentConversationId: 'root-1',
              ),
              serverAddress: '',
              repository: _FakeSubagentRepo(detailToReturn: detail),
              accountLabels: labels,
              childStream: const Stream<dynamic>.empty(),
              planStream: const Stream<dynamic>.empty(),
              sessionUpdateStream: const Stream<dynamic>.empty(),
              connectEvents: const Stream<void>.empty(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    String chipText(WidgetTester tester) => tester
        .widget<Text>(
          find.descendant(
            of: find.byKey(const Key('subagent-account-chip')),
            matching: find.byType(Text),
          ),
        )
        .data!;

    testWidgets('tài khoản chính hiện chip Main', (tester) async {
      await pumpChip(tester, 'agy:gemini-4-carbon-high');
      expect(chipText(tester), 'Main');
    });

    testWidgets('tài khoản sandbox hiện tên sandbox', (tester) async {
      await pumpChip(
        tester,
        'agy:gemini-4-carbon-high@sb-736e274708b3',
        labels: const {'sb-736e274708b3': 'Gemini phụ'},
      );
      expect(chipText(tester), 'Gemini phụ');
    });

    testWidgets('sandbox chưa có nhãn hiện Sandbox', (tester) async {
      await pumpChip(tester, 'claude-cli:claude-sonnet-5-5-high@sb-9');
      expect(chipText(tester), 'Sandbox');
    });
  });

  group('SubagentDetailView thống nhất', () {
    testWidgets(
      'hiển thị đầy đủ model, mức suy nghĩ, token, actions, file diff và full prompt',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final detail = _sampleDetail();
        final repo = _FakeSubagentRepo(detailToReturn: detail);
        final inspectedPaths = <String>[];

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SubagentDetailView(
                source: SubagentDetailSource(
                  initial: detail,
                  parentConversationId: 'root-1',
                ),
                serverAddress: 'http://127.0.0.1:8787',
                repository: repo,
                childStream: const Stream<dynamic>.empty(),
                planStream: const Stream<dynamic>.empty(),
                sessionUpdateStream: const Stream<dynamic>.empty(),
                connectEvents: const Stream<void>.empty(),
                onInspectFileChange: (path, _) => inspectedPaths.add(path),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Header: tiêu đề, model, mức suy nghĩ, token tổng (12.4k thay vì 0)
        expect(find.text('T1 · Công tắc cô lập server thử'), findsOneWidget);
        expect(find.text('Codex · GPT 6.2 Sol'), findsOneWidget);
        expect(find.text('Suy nghĩ: Cao (High)'), findsOneWidget);
        expect(find.text('12.4k'), findsOneWidget);
        expect(repo.fetchCalls, greaterThanOrEqualTo(1));

        // Tab Actions mặc định: thấy tool apply_patch & suy luận
        expect(find.text('Sửa tệp'), findsOneWidget);
        expect(find.text('Suy luận'), findsOneWidget);

        // Bấm tab Tệp đổi → thấy file thực tế (+45/-12) + PM Scope + bấm xem Diff
        await tester.tap(find.byKey(const Key('subagent-tab-files')));
        await tester.pumpAndSettle();
        expect(find.text('isolation.rs'), findsOneWidget);
        expect(find.text('+45'), findsWidgets);
        expect(find.text('-12'), findsWidgets);
        expect(find.text('server/src/main.rs'), findsOneWidget);
        await tester.tap(find.text('Diff'));
        await tester.pumpAndSettle();
        expect(inspectedPaths, [
          '/work/muop-agent/server/src/infra/isolation.rs',
        ]);

        // Bấm tab Prompt & Cấu hình → thấy full prompt + tiêu chí nghiệm thu
        await tester.tap(find.byKey(const Key('subagent-tab-prompt')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('subagent-full-prompt')), findsOneWidget);
        expect(
          find.textContaining('cô lập toàn bộ server thử'),
          findsOneWidget,
        );
        expect(find.text('cargo test sạch 100%'), findsOneWidget);
      },
    );

    testWidgets(
      'cập nhật live text & live thinking realtime qua delegation:stream và lọc đúng root',
      (tester) async {
        final childCtrl = StreamController<dynamic>.broadcast();
        addTearDown(childCtrl.close);
        final detail = _sampleDetail();
        final repo = _FakeSubagentRepo(detailToReturn: detail);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SubagentDetailView(
                source: SubagentDetailSource(
                  initial: detail,
                  parentConversationId: 'root-1',
                ),
                serverAddress: 'http://127.0.0.1:8787',
                repository: repo,
                childStream: childCtrl.stream,
                planStream: const Stream<dynamic>.empty(),
                sessionUpdateStream: const Stream<dynamic>.empty(),
                connectEvents: const Stream<void>.empty(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Stream của root khác bị bỏ qua
        childCtrl.add({
          'rootConversationId': 'other-root',
          'taskId': 'dt-1',
          'streamingText': 'nhầm phiên',
          'isRunning': true,
        });
        await tester.pump();
        expect(find.text('nhầm phiên'), findsNothing);

        // Stream đúng task → hiện live text + live thinking tức thì
        childCtrl.add({
          'rootConversationId': 'root-1',
          'taskId': 'dt-1',
          'streamingText': 'Đang chạy cargo test isolation...',
          'thinkingText': 'Kiểm tra biến MUOP_ISOLATED',
          'isRunning': true,
        });
        await tester.pump();
        await tester.pump();
        expect(find.byKey(const ValueKey('pm-task-live')), findsOneWidget);
        expect(find.text('Đang chạy cargo test isolation...'), findsOneWidget);
        expect(find.text('Đang suy nghĩ (live)'), findsOneWidget);

        // Stream kết thúc → ẩn khối live và đối soát GET
        final beforeFetch = repo.fetchCalls;
        childCtrl.add({
          'rootConversationId': 'root-1',
          'taskId': 'dt-1',
          'streamingText': '',
          'isRunning': false,
        });
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('pm-task-live')), findsNothing);
        expect(repo.fetchCalls, greaterThan(beforeFetch));
      },
    );

    testWidgets(
      'hủy sub-agent phản hồi tức thì, khóa nút, đối soát GET và không kẹt khi lỗi',
      (tester) async {
        final cancelCompleter = Completer<String?>();
        final detail = _sampleDetail();
        final repo = _FakeSubagentRepo(
          detailToReturn: detail,
          cancelCompleter: cancelCompleter,
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SubagentDetailView(
                source: SubagentDetailSource(
                  initial: detail,
                  parentConversationId: 'root-1',
                ),
                serverAddress: 'http://127.0.0.1:8787',
                repository: repo,
                childStream: const Stream<dynamic>.empty(),
                planStream: const Stream<dynamic>.empty(),
                sessionUpdateStream: const Stream<dynamic>.empty(),
                connectEvents: const Stream<void>.empty(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final beforeFetch = repo.fetchCalls;
        await tester.tap(find.byKey(const Key('subagent-cancel-btn')));
        await tester.pump();

        // Ngay khung hình đầu: hiện 'Đang hủy…' trước khi server trả lời
        expect(find.text('Đang hủy…'), findsOneWidget);
        expect(repo.cancelledTaskIds, ['dt-1']);

        // Giả lập lỗi từ server → tắt bận, hiện lỗi tiếng Việt, đối soát GET
        cancelCompleter.complete('Task đã kết thúc trước khi hủy.');
        await tester.pumpAndSettle();

        expect(find.text('Đang hủy…'), findsNothing);
        expect(find.text('Task đã kết thúc trước khi hủy.'), findsOneWidget);
        expect(repo.fetchCalls, greaterThan(beforeFetch));
      },
    );

    testWidgets(
      'showSubagentDetailSheet mở được dạng Dialog trên desktop và BottomSheet trên mobile',
      (tester) async {
        final detail = _sampleDetail(status: AgentStatus.completed);
        final repo = _FakeSubagentRepo(detailToReturn: detail);

        // Desktop (>= 840px)
        tester.view.physicalSize = const Size(1200, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (ctx) => Scaffold(
                body: ElevatedButton(
                  onPressed: () => showSubagentDetailSheet(
                    ctx,
                    source: SubagentDetailSource(initial: detail),
                    serverAddress: 'http://127.0.0.1:8787',
                    repository: repo,
                    childStream: const Stream<dynamic>.empty(),
                    planStream: const Stream<dynamic>.empty(),
                    sessionUpdateStream: const Stream<dynamic>.empty(),
                    connectEvents: const Stream<void>.empty(),
                  ),
                  child: const Text('Mở'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Mở'));
        await tester.pumpAndSettle();
        expect(find.byType(Dialog), findsOneWidget);
        expect(find.byKey(const Key('subagent-detail-view')), findsOneWidget);
        await tester.tap(find.byKey(const Key('subagent-detail-close')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('subagent-detail-view')), findsNothing);
      },
    );

    testWidgets(
      'Coordinator (isRoot): hiển thị đúng model/effort thật, nhận chat:stream & session:update và dừng tác vụ tức thì',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final chatCtrl = StreamController<dynamic>.broadcast();
        final sessionCtrl = StreamController<dynamic>.broadcast();
        addTearDown(chatCtrl.close);
        addTearDown(sessionCtrl.close);

        final started = DateTime.now().subtract(const Duration(seconds: 25));
        var currentSession = ConversationSession(
          id: 'coord-conv-1',
          title: 'Kiểm tra PM mode',
          source: 'codex-cli',
          projectName: 'muop-agent',
          projectPath: '/home/john/Documents/muop-ecosystem/muop-agent',
          status: AgentStatus.running,
          currentPhase: AgentWorkflowPhase.completed,
          createdAt: started,
          updatedAt: DateTime.now(),
          selectedModel: 'codex:gpt-5.4-high',
          contextModel: 'codex:gpt-5.4-high',
          totalInputTokens: 4200,
          totalOutputTokens: 1300,
          totalCacheTokens: 0,
          steps: const [],
          filesTouched: const [],
          commandsRun: const [],
          subagentLanes: const [],
        );

        final initialStream = ChatTurnStreamState(
          conversationId: 'coord-conv-1',
          projectPath: '/home/john/Documents/muop-ecosystem/muop-agent',
          userPrompt: 'Triển khai toàn bộ tính năng PM mode.',
          streamingText: 'Đang đọc kế hoạch...',
          isRunning: true,
          activeStepType: 'thinking',
          startedAt: started,
          provider: 'codex-cli',
          model: 'codex:gpt-5.4-high',
        );

        var stopCalls = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SubagentDetailView(
                source: SubagentDetailSource.coordinator(
                  session: currentSession,
                  activeStream: initialStream,
                  sessionReader: () => currentSession,
                ),
                serverAddress: 'http://127.0.0.1:8787',
                repository: _FakeSubagentRepo(),
                chatStream: chatCtrl.stream,
                sessionUpdateStream: sessionCtrl.stream,
                connectEvents: const Stream<void>.empty(),
                onStopTurn: () => stopCalls += 1,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Hiển thị đúng provider/model thật (Codex, KHÔNG phải hardcoded Antigravity)
        expect(find.text('Coordinator'), findsOneWidget);
        expect(find.text('Codex · GPT 5.4'), findsOneWidget);
        expect(find.text('Suy nghĩ: Cao (High)'), findsOneWidget);
        expect(find.text('5.5k'), findsOneWidget);
        expect(find.text('Đang đọc kế hoạch...'), findsOneWidget);

        // Stream của hội thoại khác bị bỏ qua
        chatCtrl.add(
          ChatTurnStreamState(
            conversationId: 'other-conv',
            projectPath: '/tmp',
            userPrompt: 'Khác',
            streamingText: 'Nhầm hội thoại',
            isRunning: true,
            activeStepType: 'responding',
            startedAt: started,
          ),
        );
        await tester.pump();
        expect(find.text('Nhầm hội thoại'), findsNothing);

        // Stream đúng hội thoại cập nhật live text & live thinking (kèm số token thinking)
        chatCtrl.add(
          ChatTurnStreamState(
            conversationId: 'coord-conv-1',
            projectPath: '/home/john/Documents/muop-ecosystem/muop-agent',
            userPrompt: 'Triển khai toàn bộ tính năng PM mode.',
            streamingText: 'Đã gọi sub-agent T1 chạy test.',
            thinkingText: 'Đang đối chiếu kết quả cargo test.',
            thinkingTokens: 820,
            isRunning: true,
            activeStepType: 'responding',
            startedAt: started,
            provider: 'codex-cli',
            model: 'codex:gpt-5.4-high',
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(find.text('Đã gọi sub-agent T1 chạy test.'), findsOneWidget);
        expect(find.text('Đang suy nghĩ (live · 820 tok)'), findsOneWidget);

        // Cập nhật session:update → lấy thêm bước & token mới từ sessionReader
        currentSession = ConversationSession(
          id: 'coord-conv-1',
          title: 'Kiểm tra PM mode',
          source: 'codex-cli',
          projectName: 'muop-agent',
          projectPath: '/home/john/Documents/muop-ecosystem/muop-agent',
          status: AgentStatus.running,
          currentPhase: AgentWorkflowPhase.completed,
          createdAt: started,
          updatedAt: DateTime.now(),
          selectedModel: 'codex:gpt-5.4-high',
          contextModel: 'codex:gpt-5.4-high',
          totalInputTokens: 8000,
          totalOutputTokens: 2000,
          totalCacheTokens: 0,
          steps: [
            AgentStep(
              stepIndex: 1,
              source: 'MODEL',
              type: 'PLANNER_RESPONSE',
              status: 'DONE',
              createdAt: DateTime.now(),
              content: '',
              thinking: '',
              toolCalls: const [
                ToolCallInfo(
                  name: 'exec_command',
                  args: {'cmd': 'cargo test'},
                  summaryLabel: 'Chạy cargo test',
                  targetPath: '',
                  repoTag: 'muop-agent',
                  resultBrief: 'ok',
                ),
              ],
              inputTokens: 0,
              outputTokens: 0,
              cacheReadTokens: 0,
              agentName: 'Coordinator',
              phase: AgentWorkflowPhase.completed,
              vietnameseTitle: 'Chạy lệnh',
              vietnameseDetail: 'cargo test',
            ),
          ],
          filesTouched: const [],
          commandsRun: const [],
          subagentLanes: const [],
        );
        sessionCtrl.add({'id': 'coord-conv-1'});
        await tester.pump();
        await tester.pump();
        expect(find.text('10.0k'), findsOneWidget);
        expect(find.text('Chạy lệnh'), findsWidgets);
        expect(find.text('cargo test'), findsOneWidget);

        // Bấm Dừng tác vụ → phản hồi tức thì 'Đang dừng…' và khóa nút
        await tester.tap(find.byKey(const Key('subagent-stop-turn-btn')));
        await tester.pump();
        expect(stopCalls, 1);
        expect(find.text('Đang dừng…'), findsOneWidget);

        // Server xác nhận dừng qua chat:stream (isRunning: false) → thu gọn thẻ live
        chatCtrl.add(
          ChatTurnStreamState(
            conversationId: 'coord-conv-1',
            projectPath: '/home/john/Documents/muop-ecosystem/muop-agent',
            userPrompt: 'Triển khai toàn bộ tính năng PM mode.',
            streamingText: '',
            isRunning: false,
            activeStepType: 'done',
            startedAt: started,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('subagent-live-card')), findsNothing);
      },
    );
  });
}
