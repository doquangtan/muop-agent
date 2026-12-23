import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/ask_questions.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/outgoing_message.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';

const _question = 'Màu yêu thích của bạn là gì?';

const _askTool = ToolCallInfo(
  name: 'ask_question',
  args: {
    'questions': [
      {
        'is_multi_select': false,
        'options': ['Đỏ', 'Xanh'],
        'question': _question,
      },
    ],
  },
  summaryLabel: 'Hỏi',
  repoTag: '',
);

AgentStep _step({
  required int index,
  required String type,
  required String content,
  List<ToolCallInfo> tools = const [],
  String status = 'DONE',
}) {
  return AgentStep(
    stepIndex: index,
    source: type == 'USER_INPUT' ? 'USER_EXPLICIT' : 'MODEL',
    type: type,
    status: status,
    createdAt: DateTime(2026, 12, 2, 10, 0, index),
    content: content,
    thinking: '',
    toolCalls: tools,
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
    id: 'cid-agy-card',
    title: 'Test thẻ câu hỏi',
    createdAt: DateTime(2026, 12, 2, 9),
    updatedAt: DateTime(2026, 12, 2, 10),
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

Future<void> _pump(
  WidgetTester tester,
  ConversationSession session, {
  bool isSending = false,
  ChatTurnStreamState? activeStream,
  List<OutgoingMessage> outgoingMessages = const [],
  void Function(String text, List<ChatImageAttachment> images)? onSend,
}) async {
  tester.view.physicalSize = const Size(1400, 1000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF00897B),
        brightness: Brightness.light,
      ),
      home: Scaffold(
        body: ChatCanvasView(
          session: session,
          outgoingMessages: outgoingMessages,
          projects: const <ProjectWorkspace>[],
          selectedProject: null,
          availableAgents: const ['Coordinator'],
          availableModels: const ['agy:gemini-test'],
          quotaScope: 'agy',
          quotaReports: const {},
          selectedAgent: 'Coordinator',
          selectedModel: 'agy:gemini-test',
          isNewConversationMode: false,
          isSending: isSending,
          activeStream: activeStream,
          onSelectProject: (_) {},
          onSelectAgent: (_) {},
          onSelectModel: (_) {},
          onStartNewConversation: () {},
          onSendMessage: (text, images) => onSend?.call(text, images),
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
  group('domain', () {
    test('đọc tham số dạng chuỗi JSON (cách server lưu)', () {
      final args = <String, dynamic>{
        'questions': '[{"is_multi_select":true,"options":["Đỏ","Xanh"],"question":"Màu?"}]',
      };
      final qs = parseAskQuestions(args);
      expect(qs, hasLength(1));
      expect(qs.single.question, 'Màu?');
      expect(qs.single.options, ['Đỏ', 'Xanh']);
      expect(qs.single.multiSelect, isTrue);
    });

    test('đọc tham số dạng danh sách và bỏ câu rỗng', () {
      final qs = parseAskQuestions(<String, dynamic>{
        'questions': [
          {
            'question': '  ',
            'options': ['A'],
          },
          {
            'question': 'Chọn?',
            'options': ['Có', '', 'Không'],
          },
        ],
      });
      expect(qs, hasLength(1));
      expect(qs.single.options, ['Có', 'Không']);
      expect(qs.single.multiSelect, isFalse);
    });

    test('JSON hỏng hoặc thiếu thì trả về rỗng', () {
      expect(parseAskQuestions({'questions': '[không hợp lệ'}), isEmpty);
      expect(parseAskQuestions({}), isEmpty);
    });

    test('đọc định dạng Claude: option có label và multiSelect', () {
      final qs = parseAskQuestions(<String, dynamic>{
        'questions': [
          {
            'question': 'Màu nào?',
            'multiSelect': true,
            'options': [
              {'label': 'Đỏ', 'description': 'Màu đỏ'},
              {'label': 'Xanh', 'description': 'Màu xanh'},
            ],
          },
        ],
      });
      expect(qs.single.options, ['Đỏ', 'Xanh']);
      expect(qs.single.multiSelect, isTrue);
    });

    test('nhận cả hai tên tool hỏi người dùng', () {
      expect(isAskQuestionTool('ask_question'), isTrue);
      expect(isAskQuestionTool('AskUserQuestion'), isTrue);
      expect(isAskQuestionTool('Bash'), isFalse);
    });

    test('ghép đáp án thành tin nhắn gửi lại model', () {
      final qs = [
        const AskQuestion(question: 'Màu?', options: ['Đỏ', 'Xanh']),
        const AskQuestion(question: 'Size?', options: ['S', 'M']),
      ];
      expect(
        formatAskAnswer(qs, ['Xanh', 'M, khác']),
        'Trả lời câu hỏi:\n- Màu?: Xanh\n- Size?: M, khác',
      );
    });
  });

  testWidgets('lượt mới nhất hiện câu hỏi và gửi đáp án đã chọn', (
    tester,
  ) async {
    final sent = <String>[];
    await _pump(
      tester,
      _session([
        _step(index: 0, type: 'USER_INPUT', content: 'Hỏi màu'),
        _step(
          index: 1,
          type: 'PLANNER_RESPONSE',
          content: '',
          tools: const [_askTool],
        ),
      ]),
      onSend: (text, _) => sent.add(text),
    );

    expect(find.text('Agent cần bạn trả lời'), findsOneWidget);
    expect(find.text(_question), findsOneWidget);
    final submit = find.widgetWithText(FilledButton, 'Gửi trả lời');
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);

    await tester.tap(find.widgetWithText(ChoiceChip, 'Xanh'));
    await tester.pump();
    expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);

    await tester.tap(submit);
    await tester.pump();
    expect(sent, ['Trả lời câu hỏi:\n- $_question: Xanh']);
  });

  testWidgets('nhập câu khác thay cho lựa chọn có sẵn', (tester) async {
    final sent = <String>[];
    await _pump(
      tester,
      _session([
        _step(index: 0, type: 'USER_INPUT', content: 'Hỏi màu'),
        _step(
          index: 1,
          type: 'PLANNER_RESPONSE',
          content: '',
          tools: const [_askTool],
        ),
      ]),
      onSend: (text, _) => sent.add(text),
    );

    await tester.enterText(find.byType(TextField).first, 'Tím');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Gửi trả lời'));
    await tester.pump();
    expect(sent, ['Trả lời câu hỏi:\n- $_question: Tím']);
  });

  testWidgets('đang gửi thì nút khóa và hiện trạng thái bận', (tester) async {
    await _pump(
      tester,
      _session([
        _step(index: 0, type: 'USER_INPUT', content: 'Hỏi màu'),
        _step(
          index: 1,
          type: 'PLANNER_RESPONSE',
          content: '',
          tools: const [_askTool],
        ),
      ]),
      isSending: true,
    );

    expect(find.text('Đang gửi…'), findsOneWidget);
    final submit = find.widgetWithText(FilledButton, 'Đang gửi…');
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);
  });

  testWidgets('lượt đã có câu trả lời phía sau thì không còn thẻ câu hỏi', (
    tester,
  ) async {
    await _pump(
      tester,
      _session([
        _step(index: 0, type: 'USER_INPUT', content: 'Hỏi màu'),
        _step(
          index: 1,
          type: 'PLANNER_RESPONSE',
          content: '',
          tools: const [_askTool],
        ),
        _step(index: 2, type: 'USER_INPUT', content: 'Trả lời: Xanh'),
        _step(index: 3, type: 'PLANNER_RESPONSE', content: 'Bạn chọn Xanh.'),
      ]),
    );

    expect(find.text('Agent cần bạn trả lời'), findsNothing);
    expect(find.widgetWithText(FilledButton, 'Gửi trả lời'), findsNothing);
  });

  testWidgets(
    'lượt bị dừng sau câu hỏi (bước kết quả bị hủy) vẫn hiện thẻ câu hỏi',
    (tester) async {
      // Đúng dữ liệu của conversation: bước hỏi rồi một bước kết quả "Step was canceled" ở cuối.
      await _pump(
        tester,
        _session([
          _step(index: 0, type: 'USER_INPUT', content: 'Hỏi màu'),
          _step(
            index: 1,
            type: 'PLANNER_RESPONSE',
            content: '',
            tools: const [_askTool],
          ),
          _step(
            index: 2,
            type: 'GENERIC',
            content: 'Step was canceled',
            status: 'CANCELED',
          ),
        ]),
      );

      expect(find.text('Agent cần bạn trả lời'), findsOneWidget);
      expect(find.text(_question), findsOneWidget);
    },
  );

  testWidgets('mô hình đã nói tiếp sau câu hỏi thì không còn thẻ câu hỏi', (
    tester,
  ) async {
    await _pump(
      tester,
      _session([
        _step(index: 0, type: 'USER_INPUT', content: 'Hỏi màu'),
        _step(
          index: 1,
          type: 'PLANNER_RESPONSE',
          content: '',
          tools: const [_askTool],
        ),
        _step(
          index: 2,
          type: 'PLANNER_RESPONSE',
          content: 'Tiếp tục làm việc.',
        ),
      ]),
    );

    expect(find.text('Agent cần bạn trả lời'), findsNothing);
  });

  group('Luôn hiện bộ câu hỏi khi lượt phản hồi cuối là ask (không phụ thuộc stream)', () {
    final claudeSession = _session([
      _step(index: 0, type: 'USER_INPUT', content: 'Lập kế hoạch'),
      _step(
        index: 1,
        type: 'PLANNER_RESPONSE',
        content: 'Kế hoạch đã trình bày: bước 1, bước 2.',
      ),
      _step(
        index: 2,
        type: 'PLANNER_RESPONSE',
        content: '',
        tools: const [
          ToolCallInfo(
            name: 'AskUserQuestion',
            args: {
              'questions': [
                {
                  'question': 'Duyệt kế hoạch?',
                  'options': [
                    {'label': 'Duyệt'},
                    {'label': 'Sửa'},
                  ],
                },
              ],
            },
            summaryLabel: 'Hỏi',
            repoTag: '',
          ),
        ],
      ),
    ]);

    ChatTurnStreamState stream({
      required bool awaitingAnswer,
      bool isRunning = true,
    }) {
      return ChatTurnStreamState(
        conversationId: 'cid-agy-card',
        projectPath: '',
        userPrompt: 'Lập kế hoạch',
        streamingText: 'Kế hoạch đã trình bày: bước 1, bước 2.',
        isRunning: isRunning,
        activeStepType: isRunning ? 'tool_use' : 'stopped',
        startedAt: DateTime(2026, 12, 4, 10),
        awaitingAnswer: awaitingAnswer,
      );
    }

    testWidgets('Claude đang chờ đáp án thì hiện thẻ dù đã có văn bản', (
      tester,
    ) async {
      await _pump(
        tester,
        claudeSession,
        activeStream: stream(awaitingAnswer: true),
      );
      expect(find.text('Agent cần bạn trả lời'), findsOneWidget);
    });

    testWidgets(
      'Claude có cờ awaitingAnswer tắt và luồng vẫn chạy vẫn hiện thẻ câu hỏi',
      (tester) async {
        await _pump(
          tester,
          claudeSession,
          activeStream: stream(awaitingAnswer: false, isRunning: true),
        );
        expect(find.text('Agent cần bạn trả lời'), findsOneWidget);
      },
    );

    testWidgets(
      'Claude luồng đã dừng vẫn hiện thẻ câu hỏi và gửi được như lượt chat mới',
      (tester) async {
        final sent = <String>[];
        await _pump(
          tester,
          claudeSession,
          activeStream: stream(awaitingAnswer: false, isRunning: false),
          onSend: (text, _) => sent.add(text),
        );
        expect(find.text('Agent cần bạn trả lời'), findsOneWidget);
        await tester.tap(find.widgetWithText(ChoiceChip, 'Duyệt'));
        await tester.pump();
        await tester.tap(find.widgetWithText(FilledButton, 'Gửi trả lời'));
        await tester.pump();
        expect(sent, ['Trả lời câu hỏi:\n- Duyệt kế hoạch?: Duyệt']);
      },
    );

    testWidgets('agy khi luồng vẫn đang chạy vẫn hiện thẻ câu hỏi', (
      tester,
    ) async {
      final agySession = _session([
        _step(index: 0, type: 'USER_INPUT', content: 'Hỏi màu'),
        _step(
          index: 1,
          type: 'PLANNER_RESPONSE',
          content: '',
          tools: const [_askTool],
        ),
      ]);
      await _pump(
        tester,
        agySession,
        activeStream: stream(awaitingAnswer: false, isRunning: true),
      );
      expect(find.text('Agent cần bạn trả lời'), findsOneWidget);
      expect(find.text(_question), findsOneWidget);
    });

    testWidgets('đang gửi đáp án thì khóa nút, gửi lỗi thì mở lại', (
      tester,
    ) async {
      OutgoingMessage msg(OutgoingStatus status) => OutgoingMessage(
        id: 'm-1',
        text: 'Trả lời câu hỏi:\n- Duyệt kế hoạch?: Duyệt',
        images: const [],
        targetKey: 'cid-agy-card',
        projectPath: '',
        model: '',
        agentName: 'Coordinator',
        createdAt: DateTime.now(),
        status: status,
        conversationId: 'cid-agy-card',
      );

      await _pump(
        tester,
        claudeSession,
        outgoingMessages: [msg(OutgoingStatus.sending)],
      );
      expect(find.widgetWithText(FilledButton, 'Đang gửi…'), findsOneWidget);

      await _pump(
        tester,
        claudeSession,
        outgoingMessages: [msg(OutgoingStatus.failed)],
      );
      expect(find.text('Gửi trả lời'), findsOneWidget);
    });
  });

  group('Trả lời câu hỏi nằm đúng thứ tự trong lịch sử', () {
    const before = 'Kế hoạch trước câu hỏi.';
    const answer = 'Trả lời câu hỏi:\n- Màu nào?: Xanh';
    const after = 'Đã chọn Xanh, tiếp tục.';

    testWidgets('nội dung trước câu hỏi, bong bóng trả lời, rồi nội dung sau', (
      tester,
    ) async {
      await _pump(
        tester,
        _session([
          _step(index: 0, type: 'USER_INPUT', content: 'Lập kế hoạch'),
          _step(
            index: 1,
            type: 'PLANNER_RESPONSE',
            content: before,
            tools: const [
              ToolCallInfo(
                name: 'AskUserQuestion',
                args: {
                  'questions': [
                    {
                      'question': 'Màu nào?',
                      'options': [
                        {'label': 'Đỏ'},
                        {'label': 'Xanh'},
                      ],
                    },
                  ],
                },
                summaryLabel: 'Hỏi',
                repoTag: '',
              ),
            ],
          ),
          _step(index: 2, type: 'USER_INPUT', content: answer),
          _step(index: 3, type: 'PLANNER_RESPONSE', content: after),
        ]),
      );

      final beforeY = tester.getCenter(find.text(before)).dy;
      final answerY = tester.getCenter(find.text(answer)).dy;
      final afterY = tester.getCenter(find.text(after)).dy;
      expect(beforeY, lessThan(answerY));
      expect(answerY, lessThan(afterY));
    });

    test('chỉ gỡ đáp án tạm khi socket xác nhận đúng mã tin', () {
      final message = OutgoingMessage(
        id: 'm-answer',
        text: formatAskAnswer(
          const [
            AskQuestion(question: 'Màu nào?', options: ['Đỏ', 'Xanh']),
          ],
          const ['Xanh'],
        ),
        images: const [],
        targetKey: 'cid-agy-card',
        projectPath: '',
        model: '',
        agentName: 'Coordinator',
        createdAt: DateTime(2026, 12, 4, 10),
        conversationId: 'cid-agy-card',
      );
      final sending = startOutgoing(const OutgoingDispatchState(), message);
      final other = settleOutgoingFromSocket(sending, 'other-answer');
      expect(other.visibleFor(message.targetKey).single.id, message.id);
      final confirmed = settleOutgoingFromSocket(other, message.id);
      expect(confirmed.visibleFor(message.targetKey), isEmpty);
    });
  });

  testWidgets('Claude chọn nhiều đáp án rồi gửi đúng định dạng', (
    tester,
  ) async {
    final sent = <String>[];
    await _pump(
      tester,
      _session([
        _step(index: 0, type: 'USER_INPUT', content: 'Hỏi màu'),
        _step(
          index: 1,
          type: 'PLANNER_RESPONSE',
          content: '',
          tools: const [
            ToolCallInfo(
              name: 'AskUserQuestion',
              args: {
                'questions': [
                  {
                    'question': 'Màu nào?',
                    'multiSelect': true,
                    'options': [
                      {'label': 'Đỏ'},
                      {'label': 'Xanh'},
                    ],
                  },
                ],
              },
              summaryLabel: 'Hỏi',
              repoTag: '',
            ),
          ],
        ),
      ]),
      onSend: (text, _) => sent.add(text),
    );

    await tester.tap(find.widgetWithText(FilterChip, 'Đỏ'));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilterChip, 'Xanh'));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Gửi trả lời'));
    await tester.pump();
    expect(sent, ['Trả lời câu hỏi:\n- Màu nào?: Đỏ, Xanh']);
  });
}
