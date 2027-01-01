import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

const _userText = 'Sửa giao diện';

const _deltaContext =
    '<muop-pm-context version="1" mode="delta">\n'
    '[PM active | depth=0/1]\n'
    '</muop-pm-context>';

const _fullContext =
    '<muop-pm-context version="1" mode="full">\n'
    '[PM active | depth=0/1]\n'
    '[Toàn bộ ngữ cảnh PM]\n'
    '</muop-pm-context>';

const _handoffContext =
    '<muop-handoff-context version="1" mode="delta">\n'
    'Các lượt trao đổi mới vừa diễn ra ở conversation gốc\n'
    '</muop-handoff-context>';

AgentStep _userStep({String hiddenPmContext = ''}) {
  return AgentStep(
    stepIndex: 0,
    source: 'USER_EXPLICIT',
    type: 'USER_INPUT',
    status: 'DONE',
    createdAt: DateTime(2026, 12, 31, 10, 0),
    content: _userText,
    thinking: '',
    toolCalls: const [],
    inputTokens: 0,
    outputTokens: 0,
    cacheReadTokens: 0,
    agentName: 'Coordinator',
    phase: AgentWorkflowPhase.contractDiscovery,
    vietnameseTitle: 'Tin nhắn',
    vietnameseDetail: '',
    hiddenPmContext: hiddenPmContext,
  );
}

ConversationSession _session(List<AgentStep> steps) {
  return ConversationSession(
    id: 'cid-delta-prompt',
    title: 'Test delta prompt',
    createdAt: DateTime(2026, 12, 31, 9),
    updatedAt: DateTime(2026, 12, 31, 10),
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
  Size size = const Size(1400, 1000),
  bool highContrast = false,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(
        seedColor: const Color(0xFF00897B),
        brightness: Brightness.light,
      ),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(highContrast: highContrast),
        child: child!,
      ),
      home: Scaffold(
        body: ChatCanvasView(
          session: session,
          projects: const [],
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
  group('AgentStep.hiddenPmContext (serialization)', () {
    test('fromJson/toJson giữ nguyên hiddenPmContext khi roundtrip', () {
      final original = _userStep(hiddenPmContext: _deltaContext);
      final json = original.toJson();

      expect(json['hiddenPmContext'], _deltaContext);

      final restored = AgentStep.fromJson(json);
      expect(restored.hiddenPmContext, _deltaContext);
      expect(restored.content, _userText);
    });

    test('toJson không ghi khóa hiddenPmContext khi rỗng', () {
      final json = _userStep().toJson();

      expect(json.containsKey('hiddenPmContext'), isFalse);
    });

    test('fromJson thiếu khóa hiddenPmContext thì mặc định rỗng', () {
      final json = _userStep().toJson()..remove('hiddenPmContext');

      expect(AgentStep.fromJson(json).hiddenPmContext, isEmpty);
    });

    test('copyWith thay đổi và giữ nguyên hiddenPmContext', () {
      final base = _userStep();
      final withContext = base.copyWith(hiddenPmContext: _fullContext);

      expect(withContext.hiddenPmContext, _fullContext);
      expect(base.hiddenPmContext, isEmpty);
      expect(withContext.copyWith().hiddenPmContext, _fullContext);
      expect(
        withContext.copyWith(content: 'khác').hiddenPmContext,
        _fullContext,
      );
    });
  });

  group('Chip Delta prompt trên bong bóng người dùng', () {
    testWidgets(
      'khối ngữ cảnh chuyển tiếp (không có thẻ PM) vẫn hiện chip và xem được',
      (tester) async {
        await _pump(
          tester,
          _session([_userStep(hiddenPmContext: _handoffContext)]),
        );

        final chip = find.byKey(const ValueKey('user-delta-prompt-chip-0'));
        expect(chip, findsOneWidget);
        expect(find.text(_userText), findsOneWidget);
        expect(find.textContaining('Ngữ cảnh tiếp tục'), findsNothing);

        await tester.tap(chip);
        await tester.pumpAndSettle();

        final content = tester.widget<SelectableText>(
          find.byKey(const Key('delta-prompt-content')),
        );
        expect(content.data, _handoffContext);
      },
    );

    testWidgets('bong bóng không có hiddenPmContext thì không hiện chip', (
      tester,
    ) async {
      await _pump(tester, _session([_userStep()]));

      expect(find.text(_userText), findsOneWidget);
      expect(
        find.byKey(const ValueKey('user-delta-prompt-chip-0')),
        findsNothing,
      );
      expect(find.text('Delta prompt'), findsNothing);
    });

    testWidgets(
      'bong bóng có hiddenPmContext (mode delta) hiện chip, giữ văn bản sạch, mở và sao chép được',
      (tester) async {
        await _pump(
          tester,
          _session([_userStep(hiddenPmContext: _deltaContext)]),
        );

        final chip = find.byKey(const ValueKey('user-delta-prompt-chip-0'));
        expect(chip, findsOneWidget);
        expect(
          find.descendant(of: chip, matching: find.text('Delta prompt')),
          findsOneWidget,
        );
        // Bong bóng chỉ hiện nội dung người dùng, không lộ khối ngữ cảnh ẩn.
        expect(find.text(_userText), findsOneWidget);
        expect(find.textContaining('muop-pm-context'), findsNothing);

        // Mở hộp thoại.
        await tester.tap(chip);
        await tester.pumpAndSettle();

        final dialog = find.byKey(const Key('delta-prompt-dialog'));
        expect(dialog, findsOneWidget);
        final content = tester.widget<SelectableText>(
          find.byKey(const Key('delta-prompt-content')),
        );
        expect(content.data, _deltaContext);
        expect(
          find.descendant(of: dialog, matching: find.text('Delta')),
          findsOneWidget,
        );

        // Sao chép: mock kênh clipboard để ghi nhận text.
        final copied = <String>[];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
              if (call.method == 'Clipboard.setData') {
                final args = call.arguments as Map;
                copied.add(args['text'] as String);
              }
              return null;
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(SystemChannels.platform, null),
        );

        final copyBtn = find.byKey(const Key('delta-prompt-copy-btn'));
        expect(
          find.descendant(of: copyBtn, matching: find.text('Sao chép')),
          findsOneWidget,
        );
        await tester.tap(copyBtn);
        await tester.pump();

        expect(copied, [_deltaContext]);
        expect(
          find.descendant(of: copyBtn, matching: find.text('Đã sao chép')),
          findsOneWidget,
        );

        // Đóng hộp thoại.
        await tester.tap(find.byKey(const Key('delta-prompt-close-btn')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('delta-prompt-dialog')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'mode full trên viewport mobile 360x640 + highContrast: nhãn Full, không tràn',
      (tester) async {
        await _pump(
          tester,
          _session([_userStep(hiddenPmContext: _fullContext)]),
          size: const Size(360, 640),
          highContrast: true,
        );

        final chip = find.byKey(const ValueKey('user-delta-prompt-chip-0'));
        expect(chip, findsOneWidget);
        expect(find.text('Delta prompt · Full'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.tap(chip);
        await tester.pumpAndSettle();

        final dialog = find.byKey(const Key('delta-prompt-dialog'));
        expect(dialog, findsOneWidget);
        expect(
          find.descendant(of: dialog, matching: find.text('Full')),
          findsOneWidget,
        );
        final content = tester.widget<SelectableText>(
          find.byKey(const Key('delta-prompt-content')),
        );
        expect(content.data, _fullContext);
        expect(tester.takeException(), isNull);

        await tester.tap(find.byKey(const Key('delta-prompt-close-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('delta-prompt-dialog')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'viewport nhỏ 320x568 + highContrast, mode full: chip và hộp thoại không tràn',
      (tester) async {
        await _pump(
          tester,
          _session([_userStep(hiddenPmContext: _fullContext)]),
          size: const Size(320, 568),
          highContrast: true,
        );

        final chip = find.byKey(const ValueKey('user-delta-prompt-chip-0'));
        expect(chip, findsOneWidget);
        expect(find.text('Delta prompt · Full'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.tap(chip);
        await tester.pumpAndSettle();

        final dialog = find.byKey(const Key('delta-prompt-dialog'));
        expect(dialog, findsOneWidget);
        expect(
          find.descendant(of: dialog, matching: find.text('Full')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: dialog,
            matching: find.byKey(const Key('delta-prompt-copy-btn')),
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        await tester.tap(find.byKey(const Key('delta-prompt-close-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('delta-prompt-dialog')), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'đóng hộp thoại trước khi timer 1.8s của nút Sao chép kết thúc: không lỗi dispose',
      (tester) async {
        await _pump(
          tester,
          _session([_userStep(hiddenPmContext: _deltaContext)]),
        );

        await tester.tap(
          find.byKey(const ValueKey('user-delta-prompt-chip-0')),
        );
        await tester.pumpAndSettle();

        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
              return null;
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(SystemChannels.platform, null),
        );

        await tester.tap(find.byKey(const Key('delta-prompt-copy-btn')));
        await tester.pump();

        // Đóng khi timer 1.8s vẫn đang chạy (chỉ trôi ~300ms).
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.byKey(const Key('delta-prompt-close-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('delta-prompt-dialog')), findsNothing);

        // Để timer kết thúc sau khi dialog đã dispose: không được ném lỗi.
        await tester.pump(const Duration(seconds: 2));
        expect(tester.takeException(), isNull);
        expect(find.byKey(const Key('delta-prompt-dialog')), findsNothing);
      },
    );
  });
}
