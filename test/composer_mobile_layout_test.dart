import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/chat/presentation/permission_mode_chip.dart';
import 'package:muop_agent/features/delegation/presentation/pm_mode_chip.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

void main() {
  ConversationSession session() => ConversationSession(
    id: 'cid-mobile-1',
    title: 'Mobile Composer',
    createdAt: DateTime(2026, 12, 23, 8),
    updatedAt: DateTime(2026, 12, 23, 9),
    status: AgentStatus.idle,
    currentPhase: AgentWorkflowPhase.completed,
    steps: const [],
    subagentLanes: const [],
    filesTouched: const [],
    commandsRun: const [],
    totalInputTokens: 0,
    totalOutputTokens: 0,
    totalCacheTokens: 0,
    source: 'claude-cli',
  );

  Future<List<String>> pumpCanvas(
    WidgetTester tester, {
    required Size size,
    ConversationSession? activeSession,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final sent = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: ChatCanvasView(
            session: activeSession ?? session(),
            projects: const <ProjectWorkspace>[],
            selectedProject: null,
            availableAgents: const ['Coordinator'],
            availableModels: const ['claude-cli:claude-sonnet-5-5'],
            quotaScope: 'claude',
            quotaReports: const {},
            selectedAgent: 'Coordinator',
            selectedModel: 'claude-cli:claude-sonnet-5-5',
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
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    return sent;
  }

  testWidgets(
    'mobile: toàn bộ control ở hàng trên trong khung text field; hàng dưới chỉ có ô nhập, đính kèm và gửi',
    (tester) async {
      final sent = await pumpCanvas(tester, size: const Size(360, 800));

      final frame = find.byKey(const Key('composer-field-frame'));
      final controlsRow = find.byKey(
        const Key('composer-compact-controls-row'),
      );
      final inputRow = find.byKey(const Key('composer-compact-input-row'));
      final textField = find.byKey(const Key('composer-text-field'));

      expect(frame, findsOneWidget);
      expect(controlsRow, findsOneWidget);
      expect(inputRow, findsOneWidget);

      final frameRect = tester.getRect(frame);
      final controlsRect = tester.getRect(controlsRow);
      final inputRect = tester.getRect(inputRow);

      // Cả 2 hàng đều nằm trọn bên trong khung text field, hàng control nằm trên hàng nhập
      expect(controlsRect.top, greaterThanOrEqualTo(frameRect.top));
      expect(controlsRect.left, greaterThanOrEqualTo(frameRect.left));
      expect(controlsRect.right, lessThanOrEqualTo(frameRect.right));
      expect(inputRect.bottom, lessThanOrEqualTo(frameRect.bottom));
      expect(inputRect.left, greaterThanOrEqualTo(frameRect.left));
      expect(inputRect.right, lessThanOrEqualTo(frameRect.right));
      expect(controlsRect.bottom, lessThanOrEqualTo(inputRect.top));

      // Các nút điều khiển nằm trong hàng trên (không còn nút chọn project/agent)
      for (final finder in [
        find.byTooltip('Lệnh / & Kỹ năng'),
        find.byType(PermissionModeChip),
        find.byType(PmModeChip),
        find.byTooltip('Hẹn giờ gửi'),
      ]) {
        expect(
          find.descendant(of: controlsRow, matching: finder),
          findsOneWidget,
        );
        expect(find.descendant(of: inputRow, matching: finder), findsNothing);
      }
      expect(find.byIcon(Icons.tune_rounded), findsNothing);
      expect(find.byTooltip('Chọn Project Workspace'), findsNothing);
      expect(find.byTooltip('Chọn Agent'), findsNothing);

      // Hàng dưới chỉ có ô nhập, nút đính kèm và nút gửi
      expect(
        find.descendant(of: inputRow, matching: textField),
        findsOneWidget,
      );
      expect(
        find.descendant(of: inputRow, matching: find.byTooltip('Đính kèm ảnh')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: inputRow,
          matching: find.byKey(const Key('composer-send-button')),
        ),
        findsOneWidget,
      );

      // Gửi tin nhắn hoạt động bình thường trên layout mobile
      await tester.enterText(textField, 'Xin chào mobile');
      await tester.pump();
      await tester.tap(find.byKey(const Key('composer-send-button')));
      await tester.pump(const Duration(milliseconds: 200));

      expect(sent, ['Xin chào mobile']);
      expect(tester.widget<TextField>(textField).controller!.text, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('mobile: focus vào ô nhập làm nổi bật viền khung ngoài', (
    tester,
  ) async {
    await pumpCanvas(tester, size: const Size(390, 844));
    final frame = find.byKey(const Key('composer-field-frame'));
    final unfocusedBorder =
        (tester.widget<AnimatedContainer>(frame).decoration as BoxDecoration)
            .border!
            .top;

    await tester.tap(find.byKey(const Key('composer-text-field')));
    await tester.pump(const Duration(milliseconds: 200));

    final focusedBorder =
        (tester.widget<AnimatedContainer>(frame).decoration as BoxDecoration)
            .border!
            .top;
    expect(focusedBorder.width, greaterThan(unfocusedBorder.width));
    expect(focusedBorder.color, isNot(equals(unfocusedBorder.color)));
    expect(tester.takeException(), isNull);
  });

  testWidgets('desktop: giữ nguyên bố cục 1 hàng trong TextField', (
    tester,
  ) async {
    await pumpCanvas(tester, size: const Size(1400, 900));

    expect(find.byKey(const Key('composer-field-frame')), findsNothing);
    expect(
      find.byKey(const Key('composer-compact-controls-row')),
      findsNothing,
    );
    expect(find.byTooltip('Chọn Project Workspace'), findsNothing);
    expect(find.byTooltip('Chọn Agent'), findsNothing);
    expect(find.byIcon(Icons.tune_rounded), findsNothing);
    expect(find.byKey(const Key('composer-compact-input-row')), findsNothing);
    expect(find.byKey(const Key('composer-text-field')), findsOneWidget);
    expect(find.byTooltip('Lệnh / & Kỹ năng'), findsOneWidget);
    expect(find.byTooltip('Hẹn giờ gửi'), findsOneWidget);
    expect(find.byTooltip('Đính kèm ảnh'), findsOneWidget);
    expect(find.byKey(const Key('composer-send-button')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
