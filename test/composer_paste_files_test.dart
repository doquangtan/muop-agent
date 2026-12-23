import 'dart:async';

import 'package:cross_file/cross_file.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/chat/presentation/chat_image_thumbs.dart';
import 'package:muop_agent/features/chat/presentation/composer_clipboard_image.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

final Uint8List _validPng = Uint8List.fromList(const [
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  0x00,
  0x00,
  0x00,
  0x0D,
  0x49,
  0x48,
  0x44,
  0x52,
  0x00,
  0x00,
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x01,
  0x08,
  0x06,
  0x00,
  0x00,
  0x00,
  0x1F,
  0x15,
  0xC4,
  0x89,
  0x00,
  0x00,
  0x00,
  0x0A,
  0x49,
  0x44,
  0x41,
  0x54,
  0x78,
  0x9C,
  0x63,
  0x00,
  0x01,
  0x00,
  0x00,
  0x05,
  0x00,
  0x01,
  0x0D,
  0x0A,
  0x2D,
  0xB4,
  0x00,
  0x00,
  0x00,
  0x00,
  0x49,
  0x45,
  0x4E,
  0x44,
  0xAE,
  0x42,
  0x60,
  0x82,
]);

Future<void> _pump(
  WidgetTester tester, {
  ConversationSession? session,
  bool isNewConversationMode = true,
  void Function(String text, List<ChatImageAttachment> images)? onSendMessage,
}) async {
  tester.view.physicalSize = const Size(1280, 900);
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
          session: session,
          projects: const <ProjectWorkspace>[],
          selectedProject: null,
          availableAgents: const ['Coordinator'],
          availableModels: const ['agy:gemini-test'],
          quotaScope: 'agy',
          quotaReports: const {},
          selectedAgent: 'Coordinator',
          selectedModel: 'agy:gemini-test',
          isNewConversationMode: isNewConversationMode,
          isSending: false,
          activeStream: null,
          onSelectProject: (_) {},
          onSelectAgent: (_) {},
          onSelectModel: (_) {},
          onStartNewConversation: () {},
          onSendMessage: onSendMessage ?? (_, _) {},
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
  await tester.pump(const Duration(milliseconds: 250));
}

Future<void> _pressPaste(WidgetTester tester) async {
  final modifier = defaultTargetPlatform == TargetPlatform.macOS
      ? LogicalKeyboardKey.metaLeft
      : LogicalKeyboardKey.controlLeft;
  await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
  await tester.sendKeyUpEvent(modifier);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 80));
}

TextEditingController _controller(WidgetTester tester) => tester
    .widget<TextField>(find.byKey(const Key('composer-text-field')))
    .controller!;

void _useLinuxShortcuts() {
  debugDefaultTargetPlatformOverride = TargetPlatform.linux;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
}

/// XFile giả có đường dẫn ảo: trên nền tảng IO, `XFile.name` luôn lấy từ đường dẫn (bỏ qua tham số `name`).
XFile _xfile(Uint8List bytes, {required String name, String? mimeType}) =>
    XFile.fromData(
      bytes,
      name: name,
      mimeType: mimeType,
      path: '/virtual/$name',
    );

void main() {
  late ClipboardImageReader originalImageReader;
  late ClipboardFilesReader originalFilesReader;

  setUp(() {
    originalImageReader = clipboardImageReader;
    originalFilesReader = clipboardFilesReader;
  });

  tearDown(() {
    clipboardImageReader = originalImageReader;
    clipboardFilesReader = originalFilesReader;
  });

  testWidgets(
    'Ctrl+V dán tệp từ clipboardFilesReader thêm chip và không dán text',
    (tester) async {
      _useLinuxShortcuts();
      clipboardImageReader = () async => null;
      clipboardFilesReader = () async => [
        _xfile(Uint8List.fromList('SELECT 1;'.codeUnits), name: 'query.sql'),
        _xfile(_validPng, name: 'diagram.png', mimeType: 'image/png'),
      ];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.getData') {
            return <String, dynamic>{'text': '/tmp/query.sql'};
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      final sent = <List<ChatImageAttachment>>[];
      await _pump(tester, onSendMessage: (_, imgs) => sent.add(imgs));

      await tester.tap(find.byKey(const Key('composer-text-field')));
      await tester.pump();
      await _pressPaste(tester);

      expect(_controller(tester).text, isEmpty);
      expect(find.byType(ChatFileChip), findsOneWidget);
      expect(find.text('query.sql'), findsOneWidget);

      await tester.tap(find.byKey(const Key('composer-send-button')));
      await tester.pump(const Duration(milliseconds: 150));

      expect(sent, hasLength(1));
      expect(sent.single.map((e) => e.name).toList(), [
        'query.sql',
        'diagram.png',
      ]);
      expect(sent.single.map((e) => e.isImage).toList(), [false, true]);
    },
  );

  testWidgets(
    'Ctrl+V khi không có ảnh và không có tệp thì vẫn dán văn bản bình thường',
    (tester) async {
      _useLinuxShortcuts();
      clipboardImageReader = () async => null;
      clipboardFilesReader = () async => const [];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.getData') {
            return <String, dynamic>{'text': 'đoạn văn bản dán'};
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      await _pump(tester);

      await tester.tap(find.byKey(const Key('composer-text-field')));
      await tester.pump();
      await _pressPaste(tester);

      expect(_controller(tester).text, 'đoạn văn bản dán');
      expect(find.byType(ChatFileChip), findsNothing);
    },
  );

  testWidgets('Ctrl+V ưu tiên ảnh clipboard trước tệp clipboard', (
    tester,
  ) async {
    _useLinuxShortcuts();
    var filesCalled = false;
    clipboardImageReader = () async => ChatImageAttachment(
      name: 'clipboard-shot.png',
      mimeType: 'image/png',
      bytes: _validPng,
    );
    clipboardFilesReader = () async {
      filesCalled = true;
      return [
        _xfile(Uint8List.fromList([1]), name: 'ignored.txt'),
      ];
    };

    await _pump(tester);

    await tester.tap(find.byKey(const Key('composer-text-field')));
    await tester.pump();
    await _pressPaste(tester);

    expect(filesCalled, isFalse);
    expect(find.byType(ChatFileChip), findsNothing);
    expect(find.byTooltip('Đính kèm ảnh (1)'), findsOneWidget);
  });

  testWidgets(
    'đổi conversation trong lúc clipboardFilesReader đang chờ không làm rơi tệp sang chat mới',
    (tester) async {
      _useLinuxShortcuts();
      final filesCompleter = Completer<List<XFile>>();
      clipboardImageReader = () async => null;
      clipboardFilesReader = () => filesCompleter.future;

      ConversationSession makeSession(String id) => ConversationSession(
        id: id,
        title: 'Chat $id',
        createdAt: DateTime(2026, 12, 24, 1, 0),
        updatedAt: DateTime(2026, 12, 24, 1, 5),
        status: AgentStatus.idle,
        currentPhase: AgentWorkflowPhase.contractDiscovery,
        steps: const [],
        subagentLanes: const [],
        filesTouched: const [],
        commandsRun: const [],
        totalInputTokens: 0,
        totalOutputTokens: 0,
        totalCacheTokens: 0,
        projectName: 'muop-agent',
        projectPath: '/workspace/muop-agent',
        selectedModel: 'agy:gemini-test',
      );

      var current = makeSession('c1');
      late StateSetter outerSetState;

      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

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
                  session: current,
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
                );
              },
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));

      await tester.tap(find.byKey(const Key('composer-text-field')));
      await tester.pump();
      await _pressPaste(tester);

      // Chuyển conversation trước khi clipboardFilesReader trả về
      outerSetState(() {
        current = makeSession('c2');
      });
      await tester.pump();

      filesCompleter.complete([
        _xfile(Uint8List.fromList([1, 2, 3]), name: 'late.txt'),
      ]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.byType(ChatFileChip), findsNothing);
      expect(find.text('late.txt'), findsNothing);
    },
  );
}
