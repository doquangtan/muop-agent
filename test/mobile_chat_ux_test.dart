import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

AgentStep _step(int index, String type, String content) {
  return AgentStep(
    stepIndex: index,
    source: type == 'USER_INPUT' ? 'USER_EXPLICIT' : 'MODEL',
    type: type,
    status: 'DONE',
    createdAt: DateTime.utc(2026, 12, 23, 12, 0, index),
    content: content,
    thinking: '',
    toolCalls: const [],
    inputTokens: 1200,
    outputTokens: 350,
    cacheReadTokens: 0,
    agentName: 'Coordinator',
    phase: AgentWorkflowPhase.completed,
    vietnameseTitle: 'Kết quả thực thi công cụ',
    vietnameseDetail: '',
  );
}

ConversationSession _session(List<AgentStep> steps) {
  return ConversationSession(
    id: 'cid-mobile-ux',
    title: 'Build IPA File',
    createdAt: DateTime.utc(2026, 12, 23, 11),
    updatedAt: DateTime.utc(2026, 12, 23, 12),
    status: AgentStatus.running,
    currentPhase: AgentWorkflowPhase.completed,
    steps: steps,
    subagentLanes: const [],
    filesTouched: [
      for (var i = 0; i < 7; i++)
        FileTouchRecord(
          path: '/repo/file_$i.dart',
          action: 'EDIT',
          addedLines: 60,
          removedLines: 5,
          timestamp: DateTime.utc(2026, 12, 23, 12, 0, i),
          agentName: 'Coordinator',
          repo: 'muop-agent',
          stepIndex: i,
        ),
    ],
    commandsRun: const [],
    totalInputTokens: 112840000,
    totalOutputTokens: 13920000,
    totalCacheTokens: 0,
    source: 'agy',
    projectName: 'muop-agent',
    projectPath: '/repo/muop-agent',
  );
}

Widget _wrapMobile(ConversationSession session, {bool isSending = true}) {
  return MaterialApp(
    theme: buildAppTheme(
      seedColor: const Color(0xFF4C8DFF),
      brightness: Brightness.dark,
    ),
    home: Scaffold(
      body: ChatCanvasView(
        session: session,
        projects: const <ProjectWorkspace>[],
        selectedProject: null,
        availableAgents: const ['Coordinator'],
        availableModels: const ['agy:gemini-4-helium-high'],
        quotaScope: 'agy',
        quotaReports: {
          'agy': QuotaReport(
            provider: 'agy',
            groups: [
              ModelQuotaGroup(
                displayName: 'Gemini',
                description: '',
                buckets: [
                  ModelQuotaBucket(
                    bucketId: 'weekly',
                    displayName: 'Tuần',
                    description: '',
                    window: 'weekly',
                    remainingFraction: 0.13,
                    remainingPercent: 13,
                    resetTime: DateTime.now()
                        .add(const Duration(days: 5))
                        .toUtc()
                        .toIso8601String(),
                  ),
                  ModelQuotaBucket(
                    bucketId: '5h',
                    displayName: '5h',
                    description: '',
                    window: '5h',
                    remainingFraction: 0.22,
                    remainingPercent: 22,
                    resetTime: DateTime.now()
                        .add(const Duration(hours: 2))
                        .toUtc()
                        .toIso8601String(),
                  ),
                ],
              ),
            ],
          ),
        },
        selectedAgent: 'Coordinator',
        selectedModel: 'agy:gemini-4-helium-high',
        modelContextLimits: const {'agy:gemini-4-helium-high': 100000},
        isNewConversationMode: false,
        isSending: isSending,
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
  );
}

void main() {
  testWidgets('mobile 320 px giữ quota cùng hàng khi có chip context', (tester) async {
    tester.view.physicalSize = const Size(320, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _wrapMobile(
        _session([]).copyWith(contextTokens: 95000),
        isSending: false,
      ),
    );
    await tester.pump();

    final model = find.byKey(const Key('model-selector-button'));
    final context = find.text('95%');
    final weekly = find.text('13%');
    final fiveHours = find.text('22%');
    for (final label in [context, weekly, fiveHours]) {
      expect(tester.getCenter(label).dy, closeTo(tester.getCenter(model).dy, 1));
    }
    expect(tester.getSize(model).width, greaterThan(25));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'mobile: banner mặc định gọn 2 hàng và có nút mở rộng / thu gọn',
    (tester) async {
      tester.view.physicalSize = const Size(360 * 2.0, 640 * 2.0);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      final steps = [
        _step(0, 'USER_INPUT', 'Build ipa giúp mình'),
        _step(1, 'PLANNER_RESPONSE', 'Đang build...'),
      ];
      final runningSubagent = SubagentLane(
        id: 'erp-worker',
        name: 'erp-worker',
        role: 'Kiểm thử API',
        targetRepo: 'muop-erp-server',
        status: AgentStatus.running,
        currentPhase: AgentWorkflowPhase.contractDiscovery,
        currentStepIndex: 3,
        currentActionText: 'Đang chạy unit test',
        currentToolName: 'run_command',
        promptBrief: '',
        steps: const [],
        progress: 0.4,
        filesModified: const [],
        parentId: 'Coordinator',
        spawned: true,
      );
      await tester.pumpWidget(
        _wrapMobile(
          _session(steps).copyWith(subagentLanes: [runningSubagent]),
        ),
      );
      await tester.pumpAndSettle();

      final toggle = find.byKey(const Key('task-banner-minimize-toggle'));
      expect(toggle, findsOneWidget);

      // Ở chế độ minimal 2 hàng: không hiện TokenPairChips dự án, ẩn dòng sub-agent, chiều cao rất gọn (<= 78px)
      expect(find.byKey(const Key('task-banner-project-tokens')), findsNothing);
      expect(
        find.byKey(const Key('task-banner-running-subagents')),
        findsNothing,
      );
      expect(find.byKey(const Key('task-banner-subagent-count')), findsOneWidget);
      final bannerPill = find.ancestor(
        of: toggle,
        matching: find.byType(AnimatedSize),
      );
      final collapsedHeight = tester.getSize(bannerPill.first).height;
      expect(collapsedHeight, lessThanOrEqualTo(78.0));
      expect(find.byKey(const Key('composer-stop-button')), findsOneWidget);

      // Bấm mở rộng -> hiện project tokens & sub-agent đang chạy, KHÔNG hiện file chips, chiều cao tăng lên
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('task-banner-project-tokens')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('task-banner-running-subagents')),
        findsOneWidget,
      );
      expect(find.text('erp-worker'), findsOneWidget);
      expect(find.textContaining('file_'), findsNothing);
      expect(
        find.text('Chưa có tệp nào bị thay đổi trong phiên này.'),
        findsNothing,
      );
      expect(tester.getSize(bannerPill.first).height, greaterThan(collapsedHeight));

      // Bấm thu gọn -> ẩn project tokens & sub-agent, quay về 2 hàng gọn gàng
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('task-banner-project-tokens')), findsNothing);
      expect(
        find.byKey(const Key('task-banner-running-subagents')),
        findsNothing,
      );
      expect(tester.getSize(bannerPill.first).height, lessThanOrEqualTo(78.0));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'mobile: scroll lên ẩn chat box + ẩn bàn phím, scroll xuống nhẹ hiện lại chat box',
    (tester) async {
      tester.view.physicalSize = const Size(360 * 2.0, 640 * 2.0);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      final steps = [
        for (var i = 0; i < 16; i++) ...[
          _step(i * 2, 'USER_INPUT', 'Câu hỏi số $i về giao diện màn nhỏ'),
          _step(
            i * 2 + 1,
            'PLANNER_RESPONSE',
            'Phản hồi chi tiết số $i\nDòng thứ hai để danh sách đủ dài để cuộn.',
          ),
        ],
      ];
      await tester.pumpWidget(_wrapMobile(_session(steps), isSending: false));
      await tester.pumpAndSettle();

      // Focus vào ô nhập trước khi cuộn
      final field = find.byKey(const Key('composer-text-field'));
      await tester.tap(field);
      await tester.pump();
      expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);

      AnimatedSlide dockSlide() => tester.widget<AnimatedSlide>(
        find
            .ancestor(
              of: find.byKey(const Key('chat-dock-island')),
              matching: find.byType(AnimatedSlide),
            )
            .first,
      );

      expect(dockSlide().offset, Offset.zero);

      // Cuộn lên đọc lịch sử cũ (với reverse: true, kéo xuống trên màn hình làm pixels tăng)
      await tester.dragFrom(const Offset(180, 220), const Offset(0, 260));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      // Bàn phím đã mất focus và chat box trượt ẩn
      expect(tester.widget<TextField>(field).focusNode!.hasFocus, isFalse);
      expect(dockSlide().offset.dy, greaterThan(0.5));

      // Cuộn xuống nhẹ (kéo lên ~40px trên màn hình làm pixels giảm) -> chat box hiện lại ngay
      await tester.dragFrom(const Offset(180, 320), const Offset(0, -45));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(dockSlide().offset, Offset.zero);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'mobile: đang ẩn chat box khi load trang lịch sử tiếp theo thì không bị bật lên lại; lỗi mất kết nối vẫn hiện lại',
    (tester) async {
      tester.view.physicalSize = const Size(360 * 2.0, 640 * 2.0);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      var steps = [
        for (var i = 10; i < 24; i++) ...[
          _step(i * 2, 'USER_INPUT', 'Câu hỏi số $i về lịch sử'),
          _step(
            i * 2 + 1,
            'PLANNER_RESPONSE',
            'Phản hồi số $i\nDòng phụ để đủ chiều cao cuộn trang.',
          ),
        ],
      ];
      String? syncBlockedReason;
      final olderCompleter = Completer<bool?>();
      late StateSetter outerSetState;

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: const Color(0xFF4C8DFF),
            brightness: Brightness.dark,
          ),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                outerSetState = setState;
                return ChatCanvasView(
                  session: _session(steps),
                  projects: const <ProjectWorkspace>[],
                  selectedProject: null,
                  availableAgents: const ['Coordinator'],
                  availableModels: const ['agy:gemini-4-helium-high'],
                  quotaScope: 'agy',
                  quotaReports: const {},
                  selectedAgent: 'Coordinator',
                  selectedModel: 'agy:gemini-4-helium-high',
                  isNewConversationMode: false,
                  isSending: false,
                  activeStream: null,
                  syncBlockedReason: syncBlockedReason,
                  onLoadOlderHistory: () => olderCompleter.future,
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
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      AnimatedSlide dockSlide() => tester.widget<AnimatedSlide>(
        find
            .ancestor(
              of: find.byKey(const Key('chat-dock-island')),
              matching: find.byType(AnimatedSlide),
            )
            .first,
      );

      // Cuộn lên đủ xa để ẩn chat box và kích hoạt load trang tiếp theo
      for (var i = 0; i < 6; i++) {
        await tester.dragFrom(const Offset(180, 220), const Offset(0, 320));
        await tester.pump(const Duration(milliseconds: 80));
        if (find.textContaining('Đang tải thêm đoạn chat cũ').evaluate().isNotEmpty) {
          break;
        }
      }
      await tester.pump(const Duration(milliseconds: 250));
      expect(dockSlide().offset.dy, greaterThan(0.5));

      // Đồng thời ConversationSyncController báo 'Đang tải lịch sử hội thoại…' -> vẫn phải giữ ẩn
      outerSetState(() => syncBlockedReason = 'Đang tải lịch sử hội thoại…');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(dockSlide().offset.dy, greaterThan(0.5));

      // Trang cũ tải xong và prepend thêm steps -> chat box vẫn giữ nguyên trạng thái ẩn
      outerSetState(() {
        steps = [
          _step(0, 'USER_INPUT', 'Câu hỏi cũ hơn 0'),
          _step(1, 'PLANNER_RESPONSE', 'Trả lời cũ hơn 0'),
          ...steps,
        ];
        syncBlockedReason = null;
      });
      olderCompleter.complete(false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(dockSlide().offset.dy, greaterThan(0.5));

      // Khi mất kết nối thật -> vẫn phải hiện lại để người dùng thấy cảnh báo / nút Thử lại
      outerSetState(() => syncBlockedReason = 'Mất kết nối');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(dockSlide().offset, Offset.zero);
      expect(tester.takeException(), isNull);
    },
  );
}
