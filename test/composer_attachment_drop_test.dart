import 'dart:async';
import 'dart:typed_data';

import 'package:cross_file/cross_file.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/outgoing_message.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/chat/presentation/chat_image_thumbs.dart';
import 'package:muop_agent/features/chat/presentation/composer_attachment_drop.dart';
import 'package:muop_agent/features/chat/presentation/outgoing_message_bubble.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

// 1x1 PNG hợp lệ để Image.memory decode không lỗi trong test.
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

/// XFile giả cho phép kiểm soát độ dài và thời điểm hoàn tất đọc byte (test trạng thái bận / đổi chat).
class _ControlledXFile extends XFile {
  _ControlledXFile({
    required String name,
    required this.reportedLength,
    required this.bytesFuture,
  }) : super.fromData(Uint8List(0), name: name, path: '/virtual/$name');

  final int reportedLength;
  final Future<Uint8List> bytesFuture;

  @override
  Future<int> length() async => reportedLength;

  @override
  Future<Uint8List> readAsBytes() => bytesFuture;
}

ConversationSession _session(String id, {List<AgentStep> steps = const []}) =>
    ConversationSession(
      id: id,
      title: 'Chat $id',
      createdAt: DateTime(2026, 12, 24, 1, 0),
      updatedAt: DateTime(2026, 12, 24, 1, 5),
      status: AgentStatus.idle,
      currentPhase: AgentWorkflowPhase.contractDiscovery,
      steps: steps,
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

AgentStep _userStep(
  int index, {
  required String content,
  List<String> fileNames = const [],
}) => AgentStep(
  stepIndex: index,
  source: 'USER_EXPLICIT',
  type: 'USER_INPUT',
  status: 'DONE',
  createdAt: DateTime(2026, 12, 24, 1, 1, index),
  content: content,
  thinking: '',
  toolCalls: const [],
  inputTokens: 12,
  outputTokens: 0,
  cacheReadTokens: 0,
  agentName: 'user',
  phase: AgentWorkflowPhase.contractDiscovery,
  vietnameseTitle: 'Người dùng',
  vietnameseDetail: '',
  fileNames: fileNames,
);

Widget _buildCanvas({
  ConversationSession? session,
  bool isNewConversationMode = true,
  bool isSending = false,
  String? syncBlockedReason,
  List<OutgoingMessage> outgoingMessages = const [],
  void Function(String text, List<ChatImageAttachment> images)? onSendMessage,
}) {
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
        availableModels: const ['agy:gemini-test'],
        quotaScope: 'agy',
        quotaReports: const {},
        selectedAgent: 'Coordinator',
        selectedModel: 'agy:gemini-test',
        isNewConversationMode: isNewConversationMode,
        isSending: isSending,
        activeStream: null,
        syncBlockedReason: syncBlockedReason,
        outgoingMessages: outgoingMessages,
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
  );
}

Future<void> _dropFiles(WidgetTester tester, List<XFile> files) async {
  final drop = tester.widget<ComposerAttachmentDrop>(
    find.byType(ComposerAttachmentDrop),
  );
  await drop.onDropFiles(files);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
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
  group('ChatImageAttachment & AgentStep.fileNames', () {
    test('phân loại isImage, đoán MIME mặc định và định dạng sizeLabel', () {
      final png = ChatImageAttachment(
        name: 'photo.png',
        mimeType: guessAttachmentMimeType('photo.png'),
        bytes: Uint8List(512),
      );
      final pdf = ChatImageAttachment(
        name: 'report.pdf',
        mimeType: guessAttachmentMimeType('report.pdf'),
        bytes: Uint8List(2048),
      );
      final unknown = ChatImageAttachment(
        name: 'archive.xyz123',
        mimeType: guessAttachmentMimeType('archive.xyz123'),
        bytes: Uint8List(2 * 1024 * 1024),
      );
      final gif = ChatImageAttachment(
        name: 'anim.gif',
        mimeType: guessAttachmentMimeType('anim.gif'),
        bytes: Uint8List(100),
      );

      expect(png.isImage, isTrue);
      expect(png.mimeType, 'image/png');
      expect(png.sizeLabel, '512 B');

      expect(pdf.isImage, isFalse);
      expect(pdf.mimeType, 'application/pdf');
      expect(pdf.sizeLabel, '2.0 KB');

      expect(unknown.isImage, isFalse);
      expect(unknown.mimeType, 'application/octet-stream');
      expect(unknown.sizeLabel, '2.0 MB');

      // Chỉ PNG/JPEG/WebP được coi là ảnh hiển thị trực tiếp
      expect(gif.isImage, isFalse);
    });

    test(
      'AgentStep.fromJson đọc fileNames, mặc định rỗng khi thiếu trường',
      () {
        final withFiles = AgentStep.fromJson({
          'stepIndex': 3,
          'type': 'USER_INPUT',
          'content': 'Đọc giúp tôi 2 tệp này',
          'fileNames': ['spec.md', 'data.csv'],
        });
        final withoutFiles = AgentStep.fromJson({
          'stepIndex': 4,
          'type': 'USER_INPUT',
          'content': 'Chỉ chữ',
        });

        expect(withFiles.fileNames, ['spec.md', 'data.csv']);
        expect(withFiles.toJson()['fileNames'], ['spec.md', 'data.csv']);
        expect(withoutFiles.fileNames, isEmpty);
        expect(withoutFiles.toJson()['fileNames'], isEmpty);
      },
    );
  });

  group('Kéo thả tệp và ảnh vào khung chat', () {
    testWidgets(
      'kéo vào hiện lớp phủ tại chỗ và thả thêm cả ảnh lẫn chip tệp theo thứ tự',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final sent = <(String, List<ChatImageAttachment>)>[];
        await tester.pumpWidget(
          _buildCanvas(onSendMessage: (t, imgs) => sent.add((t, imgs))),
        );
        await tester.pump(const Duration(milliseconds: 250));

        final dropTarget = tester.widget<DropTarget>(find.byType(DropTarget));
        expect(find.text('Thả tệp để đính kèm'), findsNothing);

        dropTarget.onDragEntered?.call(
          DropEventDetails(
            localPosition: Offset.zero,
            globalPosition: Offset.zero,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byKey(const Key('composer-drop-overlay')), findsOneWidget);
        expect(find.text('Thả tệp để đính kèm'), findsOneWidget);

        dropTarget.onDragExited?.call(
          DropEventDetails(
            localPosition: Offset.zero,
            globalPosition: Offset.zero,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('Thả tệp để đính kèm'), findsNothing);

        await _dropFiles(tester, [
          DropItemDirectory('/tmp/folder', const [], name: 'folder'),
          DropItemFile.fromData(
            _validPng,
            name: 'screen.png',
            path: '/virtual/screen.png',
            mimeType: 'image/png',
          ),
          DropItemFile.fromData(
            Uint8List.fromList('hello world'.codeUnits),
            name: 'notes.md',
            path: '/virtual/notes.md',
          ),
          DropItemFile.fromData(
            Uint8List.fromList([1, 2, 3, 4]),
            name: 'blob.bin',
            path: '/virtual/blob.bin',
          ),
        ]);

        // Bỏ qua thư mục; thêm đúng 1 ảnh + 2 tệp = 3 đính kèm
        expect(find.byType(ChatFileChip), findsNWidgets(2));
        expect(find.text('notes.md'), findsOneWidget);
        expect(find.text('blob.bin'), findsOneWidget);
        expect(find.byTooltip('Bỏ notes.md'), findsOneWidget);

        // Gửi tin kiểm tra thứ tự và phân loại isImage
        await tester.tap(find.byKey(const Key('composer-send-button')));
        await tester.pump(const Duration(milliseconds: 150));

        expect(sent, hasLength(1));
        expect(sent.single.$2.map((e) => e.name).toList(), [
          'screen.png',
          'notes.md',
          'blob.bin',
        ]);
        expect(sent.single.$2.map((e) => e.isImage).toList(), [
          true,
          false,
          false,
        ]);
        expect(sent.single.$2.last.mimeType, 'application/octet-stream');
      },
    );

    testWidgets(
      'vượt quá 6 ảnh và 10 đính kèm hoặc >20 MB bị từ chối kèm thông báo tiếng Việt',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final sent = <List<ChatImageAttachment>>[];
        await tester.pumpWidget(
          _buildCanvas(onSendMessage: (_, imgs) => sent.add(imgs)),
        );
        await tester.pump(const Duration(milliseconds: 250));

        // Thả 7 ảnh + 5 tệp + 1 tệp >20 MB: nhận tối đa 6 ảnh và 4 tệp (tổng 10)
        await _dropFiles(tester, [
          for (var i = 1; i <= 7; i++)
            _xfile(_validPng, name: 'img$i.png', mimeType: 'image/png'),
          _ControlledXFile(
            name: 'huge.zip',
            reportedLength: kMaxChatAttachmentBytes + 1,
            bytesFuture: Future.value(Uint8List(0)),
          ),
          for (var i = 1; i <= 5; i++)
            _xfile(Uint8List.fromList([i]), name: 'doc$i.txt'),
        ]);

        // Thông báo vượt giới hạn 6 ảnh, 20 MB và tổng 10 đính kèm
        expect(find.textContaining('tối đa 6 ảnh'), findsOneWidget);
        expect(find.textContaining('vượt quá 20 MB'), findsOneWidget);
        expect(find.textContaining('Tối đa 10 đính kèm'), findsOneWidget);

        await tester.tap(find.byKey(const Key('composer-send-button')));
        await tester.pump(const Duration(milliseconds: 150));

        expect(sent, hasLength(1));
        expect(sent.single, hasLength(10));
        expect(sent.single.where((a) => a.isImage), hasLength(6));
        expect(sent.single.where((a) => !a.isImage), hasLength(4));
      },
    );

    testWidgets(
      'composer bị khóa thì từ chối thả tệp kèm lý do và không thêm chip',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          _buildCanvas(syncBlockedReason: 'Đang đồng bộ tin mới…'),
        );
        await tester.pump(const Duration(milliseconds: 250));

        await _dropFiles(tester, [
          _xfile(Uint8List.fromList([1, 2, 3]), name: 'readme.md'),
        ]);

        expect(find.byType(ChatFileChip), findsNothing);
        expect(find.text('Đang đồng bộ tin mới…'), findsAtLeastNWidgets(1));
      },
    );

    testWidgets(
      'đang đọc tệp lớn hiện trạng thái ngay và đổi conversation giữa chừng không rơi tệp',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final completer = Completer<Uint8List>();
        var currentSession = _session('conv-a');
        late StateSetter outerSetState;

        await tester.pumpWidget(
          StatefulBuilder(
            builder: (context, setState) {
              outerSetState = setState;
              return _buildCanvas(
                session: currentSession,
                isNewConversationMode: false,
              );
            },
          ),
        );
        await tester.pump(const Duration(milliseconds: 250));

        final drop = tester.widget<ComposerAttachmentDrop>(
          find.byType(ComposerAttachmentDrop),
        );
        final dropFuture = drop.onDropFiles([
          _ControlledXFile(
            name: 'big-report.pdf',
            reportedLength: 1024 * 1024,
            bytesFuture: completer.future,
          ),
        ]);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // Phản hồi ngay trong khi đang đọc byte (quy tắc UI 1)
        expect(find.text('Đang đọc tệp…'), findsOneWidget);

        // Đổi sang conversation khác trước khi đọc xong
        outerSetState(() {
          currentSession = _session('conv-b');
        });
        await tester.pump();

        completer.complete(Uint8List.fromList([10, 20, 30]));
        await dropFuture;
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        // Không rơi tệp sang conv-b và không kẹt trạng thái đang đọc
        expect(find.text('Đang đọc tệp…'), findsNothing);
        expect(find.byType(ChatFileChip), findsNothing);
      },
    );

    testWidgets(
      'chip tệp không tràn ở viewport 360x640 ở composer, outgoing và lịch sử',
      (tester) async {
        tester.view.physicalSize = const Size(360, 640);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final historySession = _session(
          'conv-mobile',
          steps: [
            _userStep(
              0,
              content: 'Kiểm tra hai tệp này giúp tôi',
              fileNames: const [
                'bao-cao-tai-chinh-quy-4-nam-2026-ban-chinh-thuc.pdf',
                'schema_migration_v42_full.sql',
              ],
            ),
          ],
        );
        final outgoing = OutgoingMessage(
          id: 'out-1',
          text: 'Đang gửi kèm tệp',
          images: [
            ChatImageAttachment(
              name: 'shot.png',
              mimeType: 'image/png',
              bytes: _validPng,
            ),
            ChatImageAttachment(
              name: 'du-lieu-khach-hang-sieu-dai-2026.csv',
              mimeType: 'text/csv',
              bytes: Uint8List(4096),
            ),
          ],
          targetKey: 'conv-mobile',
          projectPath: '/workspace/muop-agent',
          model: 'agy:gemini-test',
          agentName: 'Coordinator',
          createdAt: DateTime(2026, 12, 24, 1, 2),
          status: OutgoingStatus.sending,
        );

        await tester.pumpWidget(
          _buildCanvas(
            session: historySession,
            isNewConversationMode: false,
            outgoingMessages: [outgoing],
          ),
        );
        await tester.pump(const Duration(milliseconds: 250));

        await _dropFiles(tester, [
          _xfile(
            Uint8List(8192),
            name: 'tai-lieu-ky-thuat-kien-truc-he-thong-2026.docx',
          ),
          _xfile(Uint8List(2048), name: 'config_production_environment.yaml'),
        ]);

        expect(tester.takeException(), isNull);
        // Lịch sử + outgoing + composer đều có ChatFileChip
        expect(find.byKey(const ValueKey('user_files_0')), findsOneWidget);
        expect(find.byType(OutgoingMessageBubble), findsOneWidget);
        expect(find.text('1 ảnh, 1 tệp đính kèm'), findsOneWidget);
        expect(find.byKey(const ValueKey('pending-file-0')), findsOneWidget);
        expect(find.byKey(const ValueKey('pending-file-1')), findsOneWidget);
      },
    );
  });
}
