import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/outgoing_message.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/chat/presentation/composer_clipboard_image.dart';
import 'package:muop_agent/features/chat/presentation/outgoing_message_bubble.dart';
import 'package:muop_agent/features/interactions/domain/interaction_entities.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

final _samplePng = Uint8List.fromList(List<int>.generate(64, (i) => i));

AgentStep _step({
  required int index,
  required String type,
  required String content,
  String status = 'DONE',
  DateTime? createdAt,
  List<ToolCallInfo> toolCalls = const [],
}) {
  return AgentStep(
    stepIndex: index,
    source: type == 'USER_INPUT' ? 'USER_EXPLICIT' : 'MODEL',
    type: type,
    status: status,
    createdAt: createdAt ?? DateTime(2026, 12, 23, 9, 0, index),
    content: content,
    thinking: '',
    toolCalls: toolCalls,
    inputTokens: 0,
    outputTokens: 0,
    cacheReadTokens: 0,
    agentName: 'Coordinator',
    phase: AgentWorkflowPhase.completed,
    vietnameseTitle: 'Hoàn tất',
    vietnameseDetail: '',
  );
}

ConversationSession _session({
  String id = 'cid-sync-1',
  AgentStatus status = AgentStatus.completed,
  List<AgentStep> steps = const [],
  List<FileTouchRecord> filesTouched = const [],
  List<PlanArtifactInfo> pendingPlans = const [],
  List<String> availableAgents = const ['Coordinator'],
  DateTime? updatedAt,
}) {
  return ConversationSession(
    id: id,
    title: 'Sync Lock Test $id',
    createdAt: DateTime(2026, 12, 23, 8),
    updatedAt: updatedAt ?? DateTime(2026, 12, 23, 9),
    status: status,
    currentPhase: AgentWorkflowPhase.completed,
    steps: steps,
    subagentLanes: const [],
    filesTouched: filesTouched,
    commandsRun: const [],
    totalInputTokens: 0,
    totalOutputTokens: 0,
    totalCacheTokens: 0,
    source: 'claude-cli',
    availableAgents: availableAgents,
    pendingPlans: pendingPlans,
  );
}

void main() {
  late ClipboardImageReader originalReader;

  setUp(() {
    originalReader = clipboardImageReader;
  });

  tearDown(() {
    clipboardImageReader = originalReader;
  });

  testWidgets(
    'khóa đồng bộ giữ nguyên nháp và ảnh, chặn phím tắt Enter/Ctrl+V, thử lại rồi mở khóa gửi được',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      clipboardImageReader = () async => ChatImageAttachment(
        name: 'clip.png',
        mimeType: 'image/png',
        bytes: _samplePng,
      );

      String? syncBlockedReason;
      var retrySyncCalls = 0;
      final sent = <(String, int)>[];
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
                  session: _session(
                    steps: [
                      _step(index: 0, type: 'USER_INPUT', content: 'Chào'),
                      _step(
                        index: 1,
                        type: 'PLANNER_RESPONSE',
                        content: 'Xin chào bạn!',
                      ),
                    ],
                  ),
                  projects: const <ProjectWorkspace>[],
                  selectedProject: null,
                  availableAgents: const ['Coordinator', 'Reviewer'],
                  availableModels: const [
                    'claude-cli:claude-haiku-5-5-low',
                    'claude-cli:claude-sonnet-5-5-high',
                  ],
                  quotaScope: 'claude',
                  quotaReports: const {},
                  selectedAgent: 'Coordinator',
                  selectedModel: 'claude-cli:claude-haiku-5-5-low',
                  isNewConversationMode: false,
                  isSending: false,
                  activeStream: null,
                  syncBlockedReason: syncBlockedReason,
                  onRetrySync: () => retrySyncCalls++,
                  onSelectProject: (_) {},
                  onSelectAgent: (_) {},
                  onSelectModel: (_) {},
                  onStartNewConversation: () {},
                  onSendMessage: (text, images) =>
                      sent.add((text, images.length)),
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

      // Soạn nháp và dán 1 ảnh trước khi mất kết nối
      final fieldFinder = find.byKey(const Key('composer-text-field'));
      await tester.tap(fieldFinder);
      await tester.pump();
      await tester.enterText(fieldFinder, 'Nháp chưa gửi');
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byTooltip('Đính kèm ảnh (1)'), findsOneWidget);
      expect(
        tester.widget<TextField>(fieldFinder).controller!.text,
        'Nháp chưa gửi',
      );

      // Mất kết nối -> khóa ngay, giữ nguyên nháp + ảnh, hiện nút Thử lại
      outerSetState(() => syncBlockedReason = 'Mất kết nối');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));

      expect(find.byKey(const Key('composer-blocked')), findsOneWidget);
      expect(find.text('Mất kết nối'), findsOneWidget);
      expect(find.byKey(const Key('composer-blocked-spinner')), findsNothing);
      expect(
        find.byKey(const Key('composer-sync-retry-button')),
        findsOneWidget,
      );
      expect(tester.widget<TextField>(fieldFinder).enabled, isFalse);
      expect(
        tester.widget<TextField>(fieldFinder).controller!.text,
        'Nháp chưa gửi',
      );
      expect(find.byTooltip('Đính kèm ảnh (1)'), findsOneWidget);

      // Phím tắt Enter và Ctrl+V bị chặn khi đang khóa
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump(const Duration(milliseconds: 50));
      expect(sent, isEmpty);
      expect(find.byTooltip('Đính kèm ảnh (1)'), findsOneWidget);

      // Bấm "Thử lại" gọi onRetrySync
      await tester.tap(find.byKey(const Key('composer-sync-retry-button')));
      await tester.pump();
      expect(retrySyncCalls, 1);

      // Chuyển sang "Đang đồng bộ tin mới…" -> hiện spinner, ẩn nút Thử lại, giữ nháp + ảnh
      outerSetState(() => syncBlockedReason = 'Đang đồng bộ tin mới…');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      expect(find.text('Đang đồng bộ tin mới…'), findsOneWidget);
      expect(find.byKey(const Key('composer-blocked-spinner')), findsOneWidget);
      expect(find.byKey(const Key('composer-sync-retry-button')), findsNothing);
      expect(
        tester.widget<TextField>(fieldFinder).controller!.text,
        'Nháp chưa gửi',
      );
      expect(find.byTooltip('Đính kèm ảnh (1)'), findsOneWidget);

      // Đồng bộ xong -> mở khóa, nháp & ảnh còn nguyên và gửi thành công
      outerSetState(() => syncBlockedReason = null);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      expect(find.byKey(const Key('composer-blocked')), findsNothing);
      expect(tester.widget<TextField>(fieldFinder).enabled, isTrue);

      await tester.tap(find.byKey(const Key('composer-send-button')));
      await tester.pump(const Duration(milliseconds: 150));
      expect(sent, [('Nháp chưa gửi', 1)]);
    },
  );

  testWidgets(
    'khóa stop, quyền, câu hỏi, lịch, retry và chặn cả menu đã mở từ trước khi khóa',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 1000);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      String? syncBlockedReason;
      var stopCalls = 0;
      var permCalls = 0;
      var cancelScheduleCalls = 0;
      var confirmRetryCalls = 0;
      var selectAgentCalls = 0;
      var selectModelCalls = 0;
      var sentCalls = 0;
      late StateSetter outerSetState;

      final permStream = ChatTurnStreamState(
        conversationId: 'cid-sync-1',
        projectPath: '/tmp/proj',
        userPrompt: 'Chạy lệnh',
        streamingText: 'Đang chạy…',
        isRunning: true,
        activeStepType: 'tool_use',
        startedAt: DateTime(2026, 12, 23, 9),
        permissionRequest: PermissionRequest(
          requestId: 'req-1',
          toolName: 'Bash',
          input: const {'command': 'ls -la'},
          createdAt: DateTime(2026, 12, 23, 9),
        ),
      );

      final askStep = _step(
        index: 1,
        type: 'PLANNER_RESPONSE',
        content: 'Bạn chọn phương án nào?',
        toolCalls: const [
          ToolCallInfo(
            name: 'ask_question',
            args: {
              'questions': [
                {
                  'question': 'Chọn hướng xử lý?',
                  'options': ['Phương án A', 'Phương án B'],
                },
              ],
            },
            summaryLabel: 'Hỏi người dùng',
            repoTag: 'system',
          ),
        ],
      );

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
                  session: _session(
                    status: AgentStatus.running,
                    steps: [
                      _step(index: 0, type: 'USER_INPUT', content: 'Hỏi giúp'),
                      askStep,
                    ],
                  ),
                  projects: const <ProjectWorkspace>[],
                  selectedProject: null,
                  availableAgents: const ['Coordinator', 'Reviewer'],
                  availableModels: const [
                    'claude-cli:claude-haiku-5-5-low',
                    'claude-cli:claude-sonnet-5-5-high',
                  ],
                  quotaScope: 'claude',
                  quotaReports: const {},
                  selectedAgent: 'Coordinator',
                  selectedModel: 'claude-cli:claude-haiku-5-5-low',
                  isNewConversationMode: false,
                  isSending: false,
                  activeStream: permStream,
                  syncBlockedReason: syncBlockedReason,
                  pendingSchedules: [
                    ScheduledSend(
                      id: 'sched-1',
                      conversationId: 'cid-sync-1',
                      projectPath: '/tmp/proj',
                      model: 'claude-cli:claude-haiku-5-5-low',
                      agentName: 'Coordinator',
                      prompt: 'Lịch chờ',
                      runAt: DateTime.now().add(const Duration(minutes: 15)),
                      createdAt: DateTime.now(),
                    ),
                  ],
                  pendingRetryDecisions: [
                    RetryDecision(
                      conversationId: 'cid-sync-1',
                      provider: 'claude',
                      attempt: 1,
                      maxAttempts: 3,
                      reason: '429',
                      createdAt: DateTime.now(),
                    ),
                  ],
                  onCancelSchedule: (_) async {
                    cancelScheduleCalls++;
                    return true;
                  },
                  onConfirmRetryDecision: (_) async {
                    confirmRetryCalls++;
                    return (ok: true, message: '');
                  },
                  onAnswerPermission: (_, _) async {
                    permCalls++;
                    return null;
                  },
                  onSelectProject: (_) {},
                  onSelectAgent: (_) => selectAgentCalls++,
                  onSelectModel: (_) => selectModelCalls++,
                  onStartNewConversation: () {},
                  onSendMessage: (_, _) => sentCalls++,
                  onStopTurn: () => stopCalls++,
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
      await tester.pump(const Duration(milliseconds: 300));

      // 1. Mở menu chọn Agent khi chưa có lịch? Lưu ý có pendingSchedule đang khóa composer ->
      //    trước hết kiểm tra khi bật syncBlockedReason: khóa stop, quyền, câu hỏi, lịch, retry.
      outerSetState(() => syncBlockedReason = 'Đang đồng bộ tin mới…');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));

      // Nút dừng bị khóa
      final stopBtn = tester.widget<IconButton>(
        find.byKey(const Key('composer-stop-button')),
      );
      expect(stopBtn.onPressed, isNull);
      await tester.tap(
        find.byKey(const Key('composer-stop-button')),
        warnIfMissed: false,
      );
      await tester.pump();
      expect(stopCalls, 0);

      // Quyền tool (Cho phép) bị khóa
      await tester.tap(
        find.byKey(const Key('permission-request-allow')),
        warnIfMissed: false,
      );
      await tester.pump();
      expect(permCalls, 0);

      // Quyết định retry (Hẹn gửi lại) bị khóa
      await tester.tap(
        find.byKey(const Key('retry-decision-confirm')),
        warnIfMissed: false,
      );
      await tester.pump();
      expect(confirmRetryCalls, 0);

      // Lịch hẹn giờ (Hủy) bị khóa khi đang đồng bộ
      await tester.tap(find.text('Hủy'), warnIfMissed: false);
      await tester.pump();
      expect(cancelScheduleCalls, 0);

      // Câu hỏi ask_question bị khóa
      await tester.tap(find.text('Phương án A'), warnIfMissed: false);
      await tester.tap(find.text('Gửi trả lời'), warnIfMissed: false);
      await tester.pump();
      expect(sentCalls, 0);

      // Model selector bị khóa
      final modelMenu = tester.widget<PopupMenuButton<String>>(
        find.byKey(const Key('model-selector-button')),
      );
      expect(modelMenu.enabled, isFalse);
      expect(selectAgentCalls, 0);
      expect(selectModelCalls, 0);
    },
  );

  testWidgets(
    'menu đã mở trước khi khóa đồng bộ không thể tác động khi bấm chọn',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      String? syncBlockedReason;
      final selectedModels = <String>[];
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
                  session: _session(
                    steps: [_step(index: 0, type: 'USER_INPUT', content: 'Hi')],
                    availableAgents: const ['Coordinator', 'Reviewer'],
                  ),
                  projects: const <ProjectWorkspace>[],
                  selectedProject: null,
                  availableAgents: const ['Coordinator', 'Reviewer'],
                  availableModels: const [
                    'claude-cli:claude-haiku-5-5-low',
                    'claude-cli:claude-haiku-5-5-high',
                  ],
                  quotaScope: 'claude',
                  quotaReports: const {},
                  selectedAgent: 'Coordinator',
                  selectedModel: 'claude-cli:claude-haiku-5-5-low',
                  isNewConversationMode: false,
                  isSending: false,
                  activeStream: null,
                  syncBlockedReason: syncBlockedReason,
                  onSelectProject: (_) {},
                  onSelectAgent: (_) {},
                  onSelectModel: selectedModels.add,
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

      // Mở menu chọn mức suy luận khi chat đang mở bình thường
      await tester.tap(find.byKey(const Key('model-effort-selector-button')));
      await tester.pumpAndSettle();
      expect(find.text('High'), findsOneWidget);

      // Trong lúc menu đang mở, hội thoại mất kết nối -> khóa đồng bộ
      outerSetState(() => syncBlockedReason = 'Mất kết nối');
      await tester.pump();

      // Bấm mục trong menu đã mở -> bị chặn, không gọi onSelectModel
      await tester.tap(find.text('High'));
      await tester.pumpAndSettle();
      expect(selectedModels, isEmpty);
    },
  );

  testWidgets(
    'bước ở giữa thay đổi nội dung cùng độ dài vẫn được render lại ngay',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final fixedUpdatedAt = DateTime(2026, 12, 23, 9, 30);
      var steps = [
        _step(index: 0, type: 'USER_INPUT', content: 'Lượt 1'),
        _step(index: 1, type: 'PLANNER_RESPONSE', content: 'Kết quả đầu'),
        _step(index: 2, type: 'USER_INPUT', content: 'Lượt 2'),
        _step(index: 3, type: 'PLANNER_RESPONSE', content: 'Trạng thái: AAAA'),
        _step(index: 4, type: 'USER_INPUT', content: 'Lượt 3'),
        _step(index: 5, type: 'PLANNER_RESPONSE', content: 'Kết quả cuối'),
      ];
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
                  session: _session(steps: steps, updatedAt: fixedUpdatedAt),
                  projects: const <ProjectWorkspace>[],
                  selectedProject: null,
                  availableAgents: const ['Coordinator'],
                  availableModels: const ['claude-cli:claude-haiku-5-5-low'],
                  quotaScope: 'claude',
                  quotaReports: const {},
                  selectedAgent: 'Coordinator',
                  selectedModel: 'claude-cli:claude-haiku-5-5-low',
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
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Trạng thái: AAAA'), findsOneWidget);

      // Sửa đúng bước giữa (index 3) bằng chuỗi CÙNG ĐỘ DÀI, giữ nguyên số bước và updatedAt
      outerSetState(() {
        steps = [
          steps[0],
          steps[1],
          steps[2],
          _step(
            index: 3,
            type: 'PLANNER_RESPONSE',
            content: 'Trạng thái: BBBB',
          ),
          steps[4],
          steps[5],
        ];
      });
      await tester.pump();

      expect(find.text('Trạng thái: BBBB'), findsOneWidget);
      expect(find.text('Trạng thái: AAAA'), findsNothing);
    },
  );

  testWidgets(
    'widget gửi tạm xóa ngay khi danh sách outgoing đổi và chặn thử lại lúc đang khóa',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var outgoing = <OutgoingMessage>[
        OutgoingMessage(
          id: 'out-1',
          text: 'Tin vừa gửi',
          images: const [],
          targetKey: 'cid-sync-1',
          projectPath: '/tmp/proj',
          model: 'claude-cli:claude-haiku-5-5-low',
          agentName: 'Coordinator',
          createdAt: DateTime(2026, 12, 23, 9, 5),
          status: OutgoingStatus.sending,
        ),
      ];
      String? syncBlockedReason;
      final retriedIds = <String>[];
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
                  session: _session(
                    steps: [_step(index: 0, type: 'USER_INPUT', content: 'Hi')],
                    availableAgents: const ['Coordinator', 'Reviewer'],
                  ),
                  outgoingMessages: outgoing,
                  onRetryOutgoing: (m) => retriedIds.add(m.id),
                  onCancelOutgoing: (_) {},
                  projects: const <ProjectWorkspace>[],
                  selectedProject: null,
                  availableAgents: const ['Coordinator'],
                  availableModels: const ['claude-cli:claude-haiku-5-5-low'],
                  quotaScope: 'claude',
                  quotaReports: const {},
                  selectedAgent: 'Coordinator',
                  selectedModel: 'claude-cli:claude-haiku-5-5-low',
                  isNewConversationMode: false,
                  isSending: false,
                  activeStream: null,
                  syncBlockedReason: syncBlockedReason,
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
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.byType(OutgoingMessageBubble), findsOneWidget);
      expect(find.text('Đang gửi…'), findsOneWidget);

      // Server xác nhận -> danh sách outgoing bỏ out-1: khung hình kế tiếp còn 0 widget tạm
      outerSetState(() => outgoing = const []);
      await tester.pump();
      expect(find.byType(OutgoingMessageBubble), findsNothing);
      expect(find.text('Đang gửi…'), findsNothing);

      // Gửi thất bại: giữ widget lỗi, khóa thử lại khi syncBlockedReason bật, mở thì gọi onRetryOutgoing
      outerSetState(() {
        syncBlockedReason = 'Mất kết nối';
        outgoing = [
          OutgoingMessage(
            id: 'out-2',
            text: 'Tin lỗi',
            images: const [],
            targetKey: 'cid-sync-1',
            projectPath: '/tmp/proj',
            model: 'claude-cli:claude-haiku-5-5-low',
            agentName: 'Coordinator',
            createdAt: DateTime(2026, 12, 23, 9, 6),
            status: OutgoingStatus.failed,
            error: 'Lỗi mạng',
          ),
        ];
      });
      await tester.pump();
      expect(find.byType(OutgoingMessageBubble), findsOneWidget);
      expect(find.text('Tin lỗi'), findsOneWidget);
      await tester.tap(find.byKey(const Key('outgoing-retry')));
      await tester.pump();
      expect(retriedIds, isEmpty);

      outerSetState(() => syncBlockedReason = null);
      await tester.pump();
      await tester.tap(find.byKey(const Key('outgoing-retry')));
      await tester.pump();
      expect(retriedIds, ['out-2']);
    },
  );

  testWidgets(
    'khóa đồng bộ không cản đọc, cuộn, chuyển chat hay thoát; tôn trọng reduceMotion & highContrast',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final sessionA = _session(
        id: 'conv-A',
        steps: [
          for (int i = 0; i < 10; i++) ...[
            _step(index: i * 2, type: 'USER_INPUT', content: 'A hỏi $i'),
            _step(
              index: i * 2 + 1,
              type: 'PLANNER_RESPONSE',
              content: 'A đáp $i\nDòng phụ $i',
            ),
          ],
        ],
      );
      final sessionB = _session(
        id: 'conv-B',
        steps: [
          _step(index: 0, type: 'USER_INPUT', content: 'B hỏi 0'),
          _step(index: 1, type: 'PLANNER_RESPONSE', content: 'B đáp 0'),
        ],
      );

      var currentSession = sessionA;
      String? syncReason = 'Mất kết nối';
      var popped = false;
      final loadOlderCompleter = Completer<bool?>();
      late StateSetter outerSetState;

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: const Color(0xFF4C8DFF),
            brightness: Brightness.light,
          ),
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(390, 844),
              disableAnimations: true,
              highContrast: true,
            ),
            child: StatefulBuilder(
              builder: (context, setState) {
                outerSetState = setState;
                return Scaffold(
                  appBar: AppBar(
                    leading: IconButton(
                      key: const Key('test-exit-chat'),
                      icon: const Icon(Icons.arrow_back),
                      onPressed: () => popped = true,
                    ),
                    actions: [
                      TextButton(
                        key: const Key('test-switch-to-b'),
                        onPressed: () {
                          setState(() {
                            currentSession = sessionB;
                            syncReason = null;
                          });
                        },
                        child: const Text('Chat B'),
                      ),
                    ],
                  ),
                  body: ChatCanvasView(
                    session: currentSession,
                    projects: const <ProjectWorkspace>[],
                    selectedProject: null,
                    availableAgents: const ['Coordinator'],
                    availableModels: const ['claude-cli:claude-haiku-5-5-low'],
                    quotaScope: 'claude',
                    quotaReports: const {},
                    selectedAgent: 'Coordinator',
                    selectedModel: 'claude-cli:claude-haiku-5-5-low',
                    isNewConversationMode: false,
                    isSending: false,
                    activeStream: null,
                    syncBlockedReason: syncReason,
                    onRetrySync: () {},
                    onLoadOlderHistory: () => loadOlderCompleter.future,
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
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();

      // reduceMotion: banner xuất hiện ngay trong 1 khung hình, nền đục highContrast
      expect(find.byKey(const Key('composer-blocked')), findsOneWidget);
      expect(find.byKey(const Key('composer-blocked-banner')), findsOneWidget);

      // Vẫn cuộn đọc lịch sử bình thường khi đang khóa
      final list = tester.widget<ListView>(find.byType(ListView));
      await tester.dragFrom(const Offset(195, 300), const Offset(0, 350));
      await tester.pump();
      expect(list.controller!.position.pixels, greaterThan(0));

      // Không cản chuyển sang chat B
      await tester.tap(find.byKey(const Key('test-switch-to-b')));
      await tester.pump();
      expect(find.text('B đáp 0'), findsOneWidget);
      expect(find.byKey(const Key('composer-blocked')), findsNothing);

      // Callback tải trang cũ muộn từ A không làm ảnh hưởng chat B
      loadOlderCompleter.complete(false);
      await tester.pump();
      expect(find.text('B đáp 0'), findsOneWidget);
      expect(find.byKey(const Key('composer-blocked')), findsNothing);

      // Không cản thoát (không có hộp thoại chặn màn hình)
      outerSetState(() => syncReason = 'Đang xác nhận tin đầu…');
      await tester.pump();
      await tester.tap(find.byKey(const Key('test-exit-chat')));
      await tester.pump();
      expect(popped, isTrue);
      expect(tester.takeException(), isNull);
    },
  );
}
