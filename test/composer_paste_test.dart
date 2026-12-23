import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/chat/presentation/composer_clipboard_image.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';

final _pngBytes = Uint8List.fromList(List<int>.generate(64, (i) => i));

Future<void> _pump(WidgetTester tester) async {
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
          session: null,
          projects: const <ProjectWorkspace>[],
          selectedProject: null,
          availableAgents: const ['Coordinator'],
          availableModels: const ['agy:gemini-test'],
          quotaScope: 'agy',
          quotaReports: const {},
          selectedAgent: 'Coordinator',
          selectedModel: 'agy:gemini-test',
          isNewConversationMode: true,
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

/// Nhấn Ctrl+V (Cmd+V trên macOS) khi ô nhập đang có focus.
Future<void> _pressPaste(WidgetTester tester) async {
  final modifier = defaultTargetPlatform == TargetPlatform.macOS
      ? LogicalKeyboardKey.metaLeft
      : LogicalKeyboardKey.controlLeft;
  await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
  await tester.sendKeyUpEvent(modifier);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
}

TextEditingController _controller(WidgetTester tester) => tester
    .widget<TextField>(find.byKey(const Key('composer-text-field')))
    .controller!;

/// Linux: phím tắt dán là Ctrl+V. Reset trong chính test vì binding kiểm tra
/// biến debug ngay sau thân test, trước khi tearDown ngoài chạy.
void _useLinuxShortcuts() {
  debugDefaultTargetPlatformOverride = TargetPlatform.linux;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
}

void main() {
  late ClipboardImageReader originalReader;
  late ClipboardFilesReader originalFilesReader;

  setUp(() {
    originalReader = clipboardImageReader;
    originalFilesReader = clipboardFilesReader;
    // Không gọi plugin pasteboard thật trong test: clipboard không có tệp.
    clipboardFilesReader = () async => const [];
  });

  tearDown(() {
    clipboardImageReader = originalReader;
    clipboardFilesReader = originalFilesReader;
  });

  testWidgets('Ctrl+V khi clipboard có ảnh thì đính kèm ảnh vào composer', (
    tester,
  ) async {
    _useLinuxShortcuts();
    clipboardImageReader = () async => ChatImageAttachment(
      name: 'clipboard-1.png',
      mimeType: 'image/png',
      bytes: _pngBytes,
    );
    await _pump(tester);

    await tester.tap(find.byKey(const Key('composer-text-field')));
    await tester.pump();
    await _pressPaste(tester);

    expect(find.byTooltip('Đính kèm ảnh (1)'), findsOneWidget);
    expect(_controller(tester).text, isEmpty);
  });

  testWidgets('Ctrl+V khi clipboard chỉ có text thì dán text vào con trỏ', (
    tester,
  ) async {
    _useLinuxShortcuts();
    clipboardImageReader = () async => null;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.getData') {
          return <String, dynamic>{'text': 'xin chào'};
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

    expect(_controller(tester).text, 'xin chào');
    expect(find.byTooltip('Đính kèm ảnh (1)'), findsNothing);
    expect(find.byTooltip('Đính kèm ảnh'), findsOneWidget);
  });

  testWidgets('Ctrl+V nhiều lần không vượt quá 6 ảnh', (tester) async {
    _useLinuxShortcuts();
    clipboardImageReader = () async => ChatImageAttachment(
      name: 'clipboard.png',
      mimeType: 'image/png',
      bytes: _pngBytes,
    );
    await _pump(tester);

    await tester.tap(find.byKey(const Key('composer-text-field')));
    await tester.pump();
    for (var i = 0; i < 8; i++) {
      await _pressPaste(tester);
    }

    expect(find.byTooltip('Đính kèm ảnh (6)'), findsOneWidget);
  });
}
