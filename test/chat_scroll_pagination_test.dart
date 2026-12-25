import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/quota/domain/quota_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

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
    createdAt: DateTime(2026, 11, 23, 9, 0, index),
    content: content,
    thinking: '',
    toolCalls: const [],
    inputTokens: 0,
    outputTokens: 0,
    cacheReadTokens: 0,
    agentName: 'Coordinator',
    phase: AgentWorkflowPhase.completed,
    vietnameseTitle: 'Hoàn tất',
    vietnameseDetail: '',
  );
}

ConversationSession _session(List<AgentStep> steps) {
  return ConversationSession(
    id: 'cid-scroll-1',
    title: 'Scroll Test',
    createdAt: DateTime(2026, 11, 23, 8),
    updatedAt: DateTime(2026, 11, 23, 9),
    status: AgentStatus.completed,
    currentPhase: AgentWorkflowPhase.completed,
    steps: steps,
    subagentLanes: const [],
    filesTouched: const [],
    commandsRun: const [],
    totalInputTokens: 0,
    totalOutputTokens: 0,
    totalCacheTokens: 0,
    source: 'claude-cli',
  );
}

void main() {
  testWidgets('không gọi onLoadOlderHistory khi session.steps còn rỗng', (
    tester,
  ) async {
    var loadCalls = 0;
    tester.view.physicalSize = const Size(420, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: ChatCanvasView(
            session: _session(const []),
            projects: const <ProjectWorkspace>[],
            selectedProject: null,
            availableAgents: const ['Coordinator'],
            availableModels: const ['claude-cli:claude-haiku-5-5'],
            quotaScope: 'claude',
            quotaReports: const {},
            selectedAgent: 'Coordinator',
            selectedModel: 'claude-cli:claude-haiku-5-5',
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
            onLoadOlderHistory: () async {
              loadCalls++;
              return true;
            },
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    expect(loadCalls, 0);
  });

  testWidgets(
    'lỗi tạm thời khi tải lịch sử cũ giữ banner thử lại và tải tiếp được hết lên đầu',
    (tester) async {
      tester.view.physicalSize = const Size(420, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var currentSteps = <AgentStep>[
        for (int i = 10; i < 30; i++) ...[
          _step(index: i * 2, type: 'USER_INPUT', content: 'Câu hỏi $i'),
          _step(
            index: i * 2 + 1,
            type: 'PLANNER_RESPONSE',
            content: 'Trả lời chi tiết cho lượt $i\nDòng thứ 2 của lượt $i',
          ),
        ],
      ];

      var attempt = 0;
      late StateSetter outerSetState;

      Future<bool?> handleLoadOlder() async {
        attempt++;
        if (attempt == 1) {
          // Mô phỏng timeout/lỗi mạng tạm thời ở lần đầu
          return null;
        }
        // Lần thử lại nạp toàn bộ 10 lượt đầu tiên (step 0..19)
        outerSetState(() {
          currentSteps = [
            for (int i = 0; i < 10; i++) ...[
              _step(index: i * 2, type: 'USER_INPUT', content: 'Câu hỏi $i'),
              _step(
                index: i * 2 + 1,
                type: 'PLANNER_RESPONSE',
                content: 'Trả lời chi tiết cho lượt $i\nDòng thứ 2 của lượt $i',
              ),
            ],
            ...currentSteps,
          ];
        });
        return false;
      }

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
                  session: _session(currentSteps),
                  projects: const <ProjectWorkspace>[],
                  selectedProject: null,
                  availableAgents: const ['Coordinator'],
                  availableModels: const ['claude-cli:claude-haiku-5-5'],
                  quotaScope: 'claude',
                  quotaReports: const {},
                  selectedAgent: 'Coordinator',
                  selectedModel: 'claude-cli:claude-haiku-5-5',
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
                  onLoadOlderHistory: handleLoadOlder,
                );
              },
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));

      // Cuộn lên đỉnh danh sách (với reverse: true, kéo xuống trên màn hình sẽ tăng offset)
      for (int i = 0; i < 15; i++) {
        await tester.dragFrom(const Offset(210, 200), const Offset(0, 450));
        await tester.pump(const Duration(milliseconds: 100));
        if (find
            .textContaining('Không tải được lịch sử cũ')
            .evaluate()
            .isNotEmpty) {
          break;
        }
      }

      // Lần 1 gặp lỗi -> hiện banner thử lại, KHÔNG biến mất
      expect(attempt, 1);
      final retryFinder = find.textContaining('Không tải được lịch sử cũ');
      expect(retryFinder, findsOneWidget);

      // Kéo banner vào vùng hiển thị (có thể mới nằm trong scrollCacheExtent) rồi nhấn thử lại
      await tester.ensureVisible(retryFinder);
      await tester.pumpAndSettle();
      await tester.tap(retryFinder);
      await tester.pumpAndSettle();
      expect(attempt, 2);

      // Cuộn hết lên trên cùng để thấy Câu hỏi 0 (lượt đầu tiên của hội thoại)
      for (int i = 0; i < 20; i++) {
        await tester.dragFrom(const Offset(210, 200), const Offset(0, 450));
        await tester.pump(const Duration(milliseconds: 100));
        if (find.text('Câu hỏi 0').evaluate().isNotEmpty) {
          break;
        }
      }
      await tester.pumpAndSettle();

      expect(find.text('Câu hỏi 0'), findsOneWidget);
      expect(find.textContaining('Không tải được lịch sử cũ'), findsNothing);
    },
  );

  testWidgets('cuộn xuống đáy hết cỡ thì thẻ tin nhắn cuối không bị dock che', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final steps = [
      for (int i = 0; i < 12; i++) ...[
        _step(index: i * 2, type: 'USER_INPUT', content: 'Câu hỏi $i'),
        _step(
          index: i * 2 + 1,
          type: 'PLANNER_RESPONSE',
          content: i == 11
              ? 'Tin nhắn cuối cùng hoàn chỉnh'
              : 'Trả lời lượt $i\nDòng phụ $i',
        ),
      ],
    ];

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: ChatCanvasView(
            session: _session(steps),
            projects: const <ProjectWorkspace>[],
            selectedProject: null,
            availableAgents: const ['Coordinator'],
            availableModels: const ['claude-cli:claude-haiku-5-5'],
            quotaScope: 'claude',
            quotaReports: const {},
            selectedAgent: 'Coordinator',
            selectedModel: 'claude-cli:claude-haiku-5-5',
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
    await tester.pumpAndSettle();

    final lastMsgRect = tester.getRect(
      find.text('Tin nhắn cuối cùng hoàn chỉnh'),
    );
    final dockRect = tester.getRect(find.byKey(const Key('chat-dock-island')));
    expect(lastMsgRect.bottom, lessThan(dockRect.top));
  });

  testWidgets('nền chat Telegram hiển thị mượt ở cả Dark và Light mode', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(420, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    for (final brightness in [Brightness.dark, Brightness.light]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: const Color(0xFF4C8DFF),
            brightness: brightness,
          ),
          home: Scaffold(
            body: ChatCanvasView(
              session: _session([
                _step(index: 0, type: 'USER_INPUT', content: 'Xin chào'),
                _step(index: 1, type: 'PLANNER_RESPONSE', content: 'Chào bạn!'),
              ]),
              projects: const <ProjectWorkspace>[],
              selectedProject: null,
              availableAgents: const ['Coordinator'],
              availableModels: const ['claude-cli:claude-haiku-5-5'],
              quotaScope: 'claude',
              quotaReports: const {},
              selectedAgent: 'Coordinator',
              selectedModel: 'claude-cli:claude-haiku-5-5',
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
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('chat-telegram-wallpaper')), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('desktop: các icon thao tác nằm gọn bên trong TextField', (
    tester,
  ) async {
    for (final size in const [Size(1100, 820)]) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: const Color(0xFF4C8DFF),
            brightness: Brightness.dark,
          ),
          home: Scaffold(
            body: ChatCanvasView(
              session: _session([
                _step(index: 0, type: 'USER_INPUT', content: 'Hi'),
              ]),
              projects: const <ProjectWorkspace>[],
              selectedProject: null,
              availableAgents: const ['Coordinator'],
              availableModels: const ['claude-cli:claude-haiku-5-5'],
              quotaScope: 'claude',
              quotaReports: const {},
              selectedAgent: 'Coordinator',
              selectedModel: 'claude-cli:claude-haiku-5-5',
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
      await tester.pumpAndSettle();

      final fieldFinder = find.byKey(const Key('composer-text-field'));
      expect(fieldFinder, findsOneWidget);
      expect(
        find.descendant(
          of: fieldFinder,
          matching: find.byIcon(Icons.terminal_rounded),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: fieldFinder,
          matching: find.byIcon(Icons.attach_file_rounded),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: fieldFinder,
          matching: find.byIcon(Icons.arrow_upward_rounded),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('mobile: toàn bộ icon nằm trong ô nhập, ô chữ vẫn đủ rộng', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360 * 2.0, 640 * 2.0);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: ChatCanvasView(
            session: _session([
              _step(index: 0, type: 'USER_INPUT', content: 'Hi'),
            ]),
            projects: const <ProjectWorkspace>[],
            selectedProject: null,
            availableAgents: const ['Coordinator'],
            availableModels: const ['claude-cli:claude-haiku-5-5'],
            quotaScope: 'claude',
            quotaReports: const {},
            selectedAgent: 'Coordinator',
            selectedModel: 'claude-cli:claude-haiku-5-5',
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
    await tester.pumpAndSettle();

    final fieldFinder = find.byKey(const Key('composer-text-field'));
    final frameFinder = find.byKey(const Key('composer-field-frame'));
    expect(fieldFinder, findsOneWidget);
    expect(frameFinder, findsOneWidget);
    // Icon nằm trong khung ô nhập (quy ước giao diện chat), kể cả trên mobile
    for (final icon in [
      Icons.terminal_rounded,
      Icons.schedule_send_rounded,
      Icons.attach_file_rounded,
      Icons.arrow_upward_rounded,
    ]) {
      expect(
        find.descendant(of: frameFinder, matching: find.byIcon(icon)),
        findsOneWidget,
        reason: '$icon phải nằm trong khung ô nhập',
      );
    }
    expect(find.byIcon(Icons.tune_rounded), findsNothing);
    // Ô chữ còn đủ chỗ để gõ (360pt, icon 28pt)
    expect(tester.getSize(fieldFinder).width, greaterThan(120));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'mobile đang chạy: ô nhập vẫn gõ được, nút gửi có vòng quay, nút dừng dưới header, thanh ghim không vượt 28% màn hình',
    (tester) async {
      tester.view.physicalSize = const Size(360 * 2.0, 640 * 2.0);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: const Color(0xFF4C8DFF),
            brightness: Brightness.dark,
          ),
          home: Scaffold(
            body: ChatCanvasView(
              session: _session([
                _step(index: 0, type: 'USER_INPUT', content: 'Hi'),
              ]),
              projects: const <ProjectWorkspace>[],
              selectedProject: null,
              availableAgents: const ['Coordinator'],
              availableModels: const ['claude-cli:claude-haiku-5-5'],
              quotaScope: 'claude',
              quotaReports: const {},
              selectedAgent: 'Coordinator',
              selectedModel: 'claude-cli:claude-haiku-5-5',
              isNewConversationMode: false,
              isSending: true,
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
      await tester.pumpAndSettle();

      // Thanh ghim (Coordinator đang chạy) bị giới hạn chiều cao trên mobile
      final pinnedScroll = find.ancestor(
        of: find.text('Coordinator'),
        matching: find.byType(SingleChildScrollView),
      );
      expect(pinnedScroll, findsOneWidget);
      expect(
        tester.getSize(pinnedScroll).height,
        lessThanOrEqualTo(640 * 0.28 + 0.5),
      );

      // Đang chạy: ô nhập vẫn gõ được; nút gửi giữ vòng quay (gửi chèn); nút dừng nằm dưới header
      final field = find.byKey(const Key('composer-text-field'));
      expect(field, findsOneWidget);
      expect(tester.widget<TextField>(field).readOnly, isFalse);
      expect(find.byKey(const Key('composer-stop-button')), findsOneWidget);
      expect(find.byKey(const Key('composer-send-spinner')), findsOneWidget);
      expect(find.text('Hiện khung chat'), findsNothing);
      expect(find.text('Ẩn khung chat'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'mobile: quota cùng hàng với model, hiện reset khi đủ rộng',
    (tester) async {
      tester.view.physicalSize = const Size(360 * 2.0, 640 * 2.0);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      final resetAt = DateTime.now().add(const Duration(days: 3)).toUtc();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: const Color(0xFF4C8DFF),
            brightness: Brightness.dark,
          ),
          home: Scaffold(
            body: ChatCanvasView(
              session: _session([
                _step(index: 0, type: 'USER_INPUT', content: 'Hi'),
              ]),
              projects: const <ProjectWorkspace>[],
              selectedProject: null,
              availableAgents: const ['Coordinator'],
              availableModels: const [
                'agy:gemini-4-hydrogen-high',
                'agy:gemini-4-hydrogen-low',
              ],
              quotaScope: 'agy',
              quotaReports: {
                'agy': QuotaReport(
                  provider: 'agy',
                  groups: [
                    ModelQuotaGroup(
                      displayName: 'Gemini 4',
                      description: '',
                      buckets: [
                        ModelQuotaBucket(
                          bucketId: 'weekly',
                          displayName: 'Tuần',
                          description: '',
                          window: 'weekly',
                          remainingFraction: 0.76,
                          remainingPercent: 76,
                          resetTime: resetAt.toIso8601String(),
                        ),
                        ModelQuotaBucket(
                          bucketId: '5h',
                          displayName: '5h',
                          description: '',
                          window: '5h',
                          remainingFraction: 0.6,
                          remainingPercent: 60,
                          resetTime: resetAt.toIso8601String(),
                        ),
                      ],
                    ),
                  ],
                ),
              },
              selectedAgent: 'Coordinator',
              selectedModel: 'agy:gemini-4-hydrogen-high',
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
      await tester.pumpAndSettle();

      // Mobile: vòng tròn có số % ở giữa, nhãn nằm bên phải vòng
      expect(find.text('76%'), findsOneWidget);
      expect(find.text('60%'), findsOneWidget);
      expect(find.text('Tuần'), findsOneWidget);
      final fiveHour = find.text('5h');
      expect(fiveHour, findsOneWidget);
      // Giờ reset của quota tuần (dòng 2) hiện luôn trên mobile
      expect(find.textContaining('↻'), findsWidgets);
      final model = find.byKey(const Key('model-selector-button'));
      final effort = find.byKey(const Key('model-effort-selector-button'));
      for (final width in [360.0, 320.0]) {
        tester.view.physicalSize = Size(width * 2, 1280);
        await tester.pumpAndSettle();
        final weeklyCenter = tester.getCenter(find.text('76%'));
        final fiveHourCenter = tester.getCenter(find.text('60%'));
        expect(weeklyCenter.dy, closeTo(fiveHourCenter.dy, 1));
        expect(weeklyCenter.dy, closeTo(tester.getCenter(model).dy, 1));
        expect(weeklyCenter.dy, closeTo(tester.getCenter(effort).dy, 1));
        expect(tester.getSize(model).width, greaterThan(25));
        expect(tester.getTopRight(fiveHour).dx, lessThan(width));
        expect(tester.takeException(), isNull);
      }
      expect(find.textContaining('↻'), findsNothing);
      expect(
        find.byWidgetPredicate(
          (w) => w is Tooltip &&
              (w.message?.startsWith('Tuần còn 76% · Reset') ?? false),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'đang tải lịch sử cũ: khóa thao tác chat, mở lại ngay khi lỗi tải lịch sử kết thúc',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final steps = [
        for (int i = 10; i < 30; i++) ...[
          _step(index: i * 2, type: 'USER_INPUT', content: 'Câu hỏi $i'),
          _step(
            index: i * 2 + 1,
            type: 'PLANNER_RESPONSE',
            content: 'Phản hồi dài cho lượt $i\nDòng thứ hai của lượt $i',
          ),
        ],
      ];
      final completer = Completer<bool?>();
      final sent = <String>[];

      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(
            seedColor: const Color(0xFF4C8DFF),
            brightness: Brightness.dark,
          ),
          home: Scaffold(
            body: ChatCanvasView(
              session: _session(steps),
              projects: const <ProjectWorkspace>[],
              selectedProject: null,
              availableAgents: const ['Coordinator'],
              availableModels: const ['claude-cli:claude-haiku-5-5'],
              quotaScope: 'claude',
              quotaReports: const {},
              selectedAgent: 'Coordinator',
              selectedModel: 'claude-cli:claude-haiku-5-5',
              isNewConversationMode: false,
              isSending: false,
              activeStream: null,
              onSelectProject: (_) {},
              onSelectAgent: (_) {},
              onSelectModel: (_) {},
              onStartNewConversation: () {},
              onSendMessage: (text, _) => sent.add(text),
              onStopTurn: () {},
              onOpenFileBrowser: () {},
              onOpenChangesTab: () {},
              onInspectFileChange: (_, _) {},
              onDownloadFile: (_) {},
              onOpenDownloadedFile: (_) {},
              onLoadOlderHistory: () => completer.future,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));

      // Cuộn lên đỉnh để kích hoạt tải lịch sử cũ từ server
      for (int i = 0; i < 16; i++) {
        await tester.dragFrom(const Offset(600, 200), const Offset(0, 450));
        await tester.pump(const Duration(milliseconds: 80));
        if (find.text('Đang tải lịch sử cũ…').evaluate().isNotEmpty) break;
      }

      // Trong lúc đang tải lịch sử cũ: khóa khung nhập + nút gửi nhưng không cản cuộn
      expect(find.byKey(const Key('composer-blocked')), findsOneWidget);
      expect(find.text('Đang tải lịch sử cũ…'), findsOneWidget);
      expect(find.byKey(const Key('composer-blocked-spinner')), findsOneWidget);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('composer-text-field')))
            .enabled,
        isFalse,
      );
      expect(
        tester
            .widget<IconButton>(find.byKey(const Key('composer-send-button')))
            .onPressed,
        isNull,
      );

      // Lỗi tải lịch sử cũ (trả về null): chỉ kết thúc lần tải đó và mở lại chat
      completer.complete(null);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byKey(const Key('composer-blocked')), findsNothing);
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('composer-text-field')))
            .enabled,
        isTrue,
      );
      expect(sent, isEmpty);
    },
  );

  testWidgets(
    'đang đọc phía trên (>= 120px) khi có tin mới: giữ điểm đọc và hiện pill Có tin mới',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      var steps = [
        for (int i = 0; i < 16; i++) ...[
          _step(index: i * 2, type: 'USER_INPUT', content: 'Câu hỏi $i'),
          _step(
            index: i * 2 + 1,
            type: 'PLANNER_RESPONSE',
            content: 'Phản hồi lượt $i\nNội dung chi tiết dòng 2 của lượt $i',
          ),
        ],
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
                  session: _session(steps),
                  projects: const <ProjectWorkspace>[],
                  selectedProject: null,
                  availableAgents: const ['Coordinator'],
                  availableModels: const ['claude-cli:claude-haiku-5-5'],
                  quotaScope: 'claude',
                  quotaReports: const {},
                  selectedAgent: 'Coordinator',
                  selectedModel: 'claude-cli:claude-haiku-5-5',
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

      // Cuộn lên phía trên (> 120px) để đọc các lượt cũ hơn
      await tester.dragFrom(const Offset(600, 260), const Offset(0, 500));
      await tester.pumpAndSettle();

      final scrollView = tester.widget<ListView>(find.byType(ListView));
      final pixelsBefore = scrollView.controller!.position.pixels;
      expect(pixelsBefore, greaterThanOrEqualTo(120));

      // Tin mới đến ở cuối hội thoại
      outerSetState(() {
        steps = [
          ...steps,
          _step(index: 32, type: 'USER_INPUT', content: 'Câu hỏi mới nhất'),
          _step(
            index: 33,
            type: 'PLANNER_RESPONSE',
            content: 'Phản hồi mới nhất vừa đến',
          ),
        ];
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // Không tự kéo xuống đáy (vẫn giữ >= 120px) và hiện pill "Có tin mới"
      expect(scrollView.controller!.position.pixels, greaterThanOrEqualTo(120));
      final pill = find.byKey(const Key('chat-new-messages-pill'));
      expect(pill, findsOneWidget);
      expect(find.text('Có tin mới'), findsOneWidget);

      // Bấm pill "Có tin mới" để cuộn xuống đáy và ẩn pill
      await tester.tap(pill);
      await tester.pumpAndSettle();
      expect(scrollView.controller!.position.pixels, lessThan(1.0));
      expect(find.byKey(const Key('chat-new-messages-pill')), findsNothing);
    },
  );
}
