import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/widgets/token_pair_chips.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/server_files/domain/server_file_entities.dart';
import 'package:muop_agent/features/server_files/domain/server_files_repository.dart';
import 'package:muop_agent/features/server_files/presentation/server_file_browser_sheet.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/sftp/data/download_queue.dart';

class _FakeServerFilesRepo implements ServerFilesRepository {
  _FakeServerFilesRepo({
    required this.gitStatus,
    this.commitCompleter,
    this.commitResponse,
    this.entries = const [],
  });

  final List<ServerFileEntry> entries;
  final List<String> openedDownloads = [];
  ServerGitStatus gitStatus;
  Completer<GitCommitCreateResponse>? commitCompleter;
  GitCommitCreateResponse? commitResponse;
  int fetchGitStatusCalls = 0;
  final List<String> committedMessages = [];

  @override
  Future<ServerDirListResponse> fetchServerDirectory({
    required String address,
    required String path,
    bool showHidden = false,
  }) async {
    return ServerDirListResponse(
      ok: true,
      currentPath: path,
      parentPath: '/',
      entries: entries,
    );
  }

  @override
  Future<ServerGitStatus> fetchGitStatus({
    required String address,
    required String projectPath,
  }) async {
    fetchGitStatusCalls += 1;
    return gitStatus;
  }

  @override
  Future<GitCommitCreateResponse> commitGitChanges({
    required String address,
    required String projectPath,
    required String message,
    bool stageAll = true,
  }) async {
    committedMessages.add(message);
    if (commitCompleter != null) {
      return commitCompleter!.future;
    }
    return commitResponse ??
        const GitCommitCreateResponse(
          ok: true,
          message: 'Đã commit thành công 2 tệp (abc1234)',
          commitHash: 'abc1234',
          branch: 'main',
          committedFiles: 2,
        );
  }

  @override
  Future<FileDownloadResult> downloadFileFromServer({
    required String address,
    required String remotePath,
    void Function(int receivedBytes, int totalBytes)? onProgress,
  }) async => const FileDownloadResult(
    ok: true,
    savedPath: 'content://media/external/downloads/42',
    sizeBytes: 100,
  );

  @override
  Future<ServerFileLinesResponse> fetchServerFileLines({
    required String address,
    required String path,
    required int offset,
    int limit = 200,
  }) async => ServerFileLinesResponse.failure(path, 'stub');

  @override
  String getFileDownloadUrl({
    required String address,
    required String remotePath,
  }) => '';

  @override
  Future<({bool ok, String error})> openDownloadedFile(String savedPath) async {
    openedDownloads.add(savedPath);
    return (ok: true, error: '');
  }

  @override
  Future<ServerFileReadResponse> readServerFile({
    required String address,
    required String path,
  }) async => ServerFileReadResponse(
    ok: false,
    path: path,
    name: '',
    size: 0,
    isBinary: false,
    isImage: false,
    content: '',
    gitDiff: '',
    error: 'stub',
  );

  @override
  Future<ServerFileOpResult> writeServerFile({
    required String address,
    required String path,
    required String content,
    int? expectedMtimeMs,
    bool create = false,
    bool createOnly = false,
  }) async => ServerFileOpResult(ok: true, path: path);

  @override
  Future<ServerFileOpResult> createServerPath({
    required String address,
    required String path,
    required bool isDirectory,
  }) async => ServerFileOpResult(ok: true, path: path);

  @override
  Future<ServerFileOpResult> renameServerPath({
    required String address,
    required String from,
    required String to,
  }) async => ServerFileOpResult(ok: true, path: to);

  @override
  Future<ServerFileOpResult> deleteServerPath({
    required String address,
    required String path,
    bool permanent = false,
  }) async => ServerFileOpResult(ok: true, path: path);
}

ChatCanvasView _buildCanvas({
  required ConversationSession session,
  required ProjectWorkspace project,
  ServerGitStatus? gitStatus,
  ChatTurnStreamState? activeStream,
  int projectIn = 0,
  int projectOut = 0,
}) {
  return ChatCanvasView(
    session: session,
    projects: [project],
    selectedProject: project,
    availableAgents: const ['Coordinator'],
    availableModels: const ['codex:gpt-5.4-high'],
    quotaScope: 'codex',
    quotaReports: const {},
    selectedAgent: 'Coordinator',
    selectedModel: 'codex:gpt-5.4-high',
    isNewConversationMode: false,
    isSending: false,
    activeStream: activeStream,
    onSelectProject: (_) {},
    onSelectAgent: (_) {},
    onSelectModel: (_) {},
    onStartNewConversation: () {},
    onSendMessage: (_, _) {},
    serverBaseUrl: 'http://127.0.0.1:8787',
    onStopTurn: () {},
    onOpenFileBrowser: () {},
    onOpenChangesTab: () {},
    onInspectFileChange: (_, _) {},
    onDownloadFile: (_) {},
    onOpenDownloadedFile: (_) {},
    gitStatus: gitStatus,
    projectTotalInputTokens: projectIn,
    projectTotalOutputTokens: projectOut,
  );
}

void main() {
  for (final (name, button, hidden) in [
    ('release.APK', 'Chia sẻ', 'Mở tệp'),
    ('readme.pdf', 'Mở tệp', 'Chia sẻ'),
  ]) {
    testWidgets('Android hiển thị $button cho tệp $name đã lưu vào Downloads', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(390, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final queue = DownloadQueue();
      addTearDown(queue.dispose);
      final repository = _FakeServerFilesRepo(
        gitStatus: const ServerGitStatus(ok: true, isRepo: false, kinds: {}),
        entries: [
          ServerFileEntry(
            name: name,
            path: '/downloads/$name',
            isDir: false,
            size: 100,
            modifiedAt: DateTime(2026),
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ServerFileBrowserSheetView(
              serverAddress: 'http://127.0.0.1:8787',
              initialPath: '/downloads',
              projects: const [],
              sessionFiles: const [],
              repository: repository,
              downloadQueue: queue,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Tải về'));
      await tester.pumpAndSettle();
      expect(find.text('Đã lưu $name'), findsOneWidget);
      expect(find.text(hidden), findsNothing);
      final action = find.widgetWithText(FilledButton, button);
      expect(action, findsOneWidget);
      await tester.tap(action);
      await tester.pump();
      expect(
        repository.openedDownloads,
        ['content://media/external/downloads/42'],
      );
    });
  }


  group('TokenPairChips & Chat Bubbles & Task Banner', () {
    test('formatCompactTokenCount và estimatePromptTokens định dạng chính xác', () {
      expect(formatCompactTokenCount(0), '0');
      expect(formatCompactTokenCount(420), '420');
      expect(formatCompactTokenCount(1250), '1.3k');
      expect(formatCompactTokenCount(45200), '45k');
      expect(formatCompactTokenCount(1500000), '1.50M');
      expect(formatExactTokenCount(12450), '12,450');
      expect(estimatePromptTokens('hello world'), greaterThan(0));
    });

    testWidgets(
      'bong bóng User & AI hiện chip In/Out token; Banner Task hiện token toàn dự án và đúng Git changes',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final now = DateTime.now();
        final project = ProjectWorkspace(
          id: 'muop-agent',
          name: 'muop-agent',
          path: '/work/muop-agent',
          sessionCount: 3,
          runningCount: 0,
          totalInputTokens: 125000,
          totalOutputTokens: 18400,
        );
        final session = ConversationSession(
          id: 'sess-1',
          title: 'Kiểm tra token',
          source: 'codex',
          projectName: 'muop-agent',
          projectPath: '/work/muop-agent',
          status: AgentStatus.completed,
          currentPhase: AgentWorkflowPhase.completed,
          createdAt: now.subtract(const Duration(minutes: 2)),
          updatedAt: now,
          totalInputTokens: 5400,
          totalOutputTokens: 980,
          totalCacheTokens: 0,
          steps: [
            AgentStep(
              stepIndex: 0,
              source: 'USER_EXPLICIT',
              type: 'USER_INPUT',
              status: 'DONE',
              createdAt: now.subtract(const Duration(seconds: 30)),
              content: 'Hãy cập nhật token chips và git commit.',
              thinking: '',
              toolCalls: const [],
              inputTokens: 120,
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
              createdAt: now.subtract(const Duration(seconds: 10)),
              content: 'Đã hoàn tất cập nhật token chips.',
              thinking: '',
              toolCalls: const [],
              inputTokens: 3200,
              outputTokens: 640,
              cacheReadTokens: 0,
              agentName: 'Coordinator',
              phase: AgentWorkflowPhase.completed,
              vietnameseTitle: 'Phản hồi',
              vietnameseDetail: '',
              model: 'codex:gpt-5.4-high',
            ),
          ],
          // Cố tình đặt filesTouched khác với gitStatus (1 file) để chắc chắn banner dùng gitStatus (3 file)
          filesTouched: [
            FileTouchRecord(
              path: '/work/muop-agent/old.dart',
              action: 'EDIT',
              repo: 'muop-agent',
              agentName: 'Coordinator',
              stepIndex: 1,
              timestamp: now,
              addedLines: 1,
              removedLines: 1,
            ),
          ],
          commandsRun: const [],
          subagentLanes: const [],
        );

        const gitStatus = ServerGitStatus(
          ok: true,
          isRepo: true,
          repoRoot: '/work/muop-agent',
          branch: 'main',
          kinds: {
            '/work/muop-agent/a.dart': 'modified',
            '/work/muop-agent/b.dart': 'created',
            '/work/muop-agent/c.dart': 'deleted',
          },
          changes: [
            GitFileChange(
              path: '/work/muop-agent/a.dart',
              relativePath: 'a.dart',
              status: 'modified',
              addedLines: 30,
              removedLines: 5,
            ),
            GitFileChange(
              path: '/work/muop-agent/b.dart',
              relativePath: 'b.dart',
              status: 'created',
              addedLines: 50,
              removedLines: 0,
            ),
            GitFileChange(
              path: '/work/muop-agent/c.dart',
              relativePath: 'c.dart',
              status: 'deleted',
              addedLines: 0,
              removedLines: 12,
            ),
          ],
          totalAddedLines: 80,
          totalRemovedLines: 17,
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: _buildCanvas(
                session: session,
                project: project,
                gitStatus: gitStatus,
                projectIn: 125000,
                projectOut: 18400,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1. Bong bóng User hiện chip In 120 · Out 0 BÊN TRONG bong bóng chat và canh phải toàn bộ
        final userBubbleFinder = find.byKey(const Key('chat-user-bubble'));
        expect(
          find.descendant(
            of: userBubbleFinder,
            matching: find.byKey(const ValueKey('user-tokens-0')),
          ),
          findsOneWidget,
        );
        final userColumn = tester.widget<Column>(
          find
              .descendant(of: userBubbleFinder, matching: find.byType(Column))
              .first,
        );
        expect(userColumn.crossAxisAlignment, CrossAxisAlignment.end);
        final userText = tester.widget<Text>(
          find.descendant(
            of: userBubbleFinder,
            matching: find.text('Hãy cập nhật token chips và git commit.'),
          ),
        );
        expect(userText.textAlign, TextAlign.left);
        expect(find.text('In 120'), findsOneWidget);
        expect(find.text('Out 0'), findsOneWidget);
        // Bong bóng user ngắn không được tự giãn ra maxWidth (660px)
        expect(tester.getSize(userBubbleFinder).width, lessThan(600));

        // 2. Bong bóng AI hiện chip In 3.2k · Out 640 BÊN TRONG bong bóng chat,
        //    cùng hàng Wrap với chip actions/files; bên dưới vẫn hiện model - thời gian như cũ
        final aiTokensFinder = find.byKey(const ValueKey('ai-tokens-0'));
        expect(aiTokensFinder, findsOneWidget);
        expect(find.text('In 3.2k'), findsOneWidget);
        expect(find.text('Out 640'), findsOneWidget);
        expect(
          find.ancestor(of: aiTokensFinder, matching: find.byType(Wrap)),
          findsWidgets,
        );
        // Phần footer bên dưới vẫn có response_meta và KHÔNG chứa ai-tokens
        final responseMetaFinder = find.byKey(const ValueKey('response_meta_0'));
        expect(responseMetaFinder, findsOneWidget);
        final footerRow = find.ancestor(
          of: responseMetaFinder,
          matching: find.byType(Row),
        );
        expect(
          find.descendant(of: footerRow.at(1), matching: aiTokensFinder),
          findsNothing,
        );
        // Chip files (1 tệp) nằm cùng Wrap với ai-tokens bên trong thẻ AI
        final filesChipFinder = find.text('1 tệp');
        if (filesChipFinder.evaluate().isNotEmpty) {
          final aiWrap = find.ancestor(
            of: aiTokensFinder,
            matching: find.byType(Wrap),
          ).first;
          expect(
            find.descendant(of: aiWrap, matching: filesChipFinder),
            findsOneWidget,
          );
        }

        // 3. Banner Task hiện đúng Git changes (3 tệp, +80, -17) và token toàn dự án (In 125k · Out 18k)
        expect(find.text('3 tệp đã cập nhật'), findsOneWidget);
        expect(find.text('+80'), findsOneWidget);
        expect(find.text('-17'), findsOneWidget);
        expect(
          find.byKey(const Key('task-banner-project-tokens')),
          findsOneWidget,
        );
        expect(find.text('In 125k'), findsOneWidget);
        expect(find.text('Out 18k'), findsOneWidget);
      },
    );

    testWidgets(
      'bong bóng user ngắn có ảnh đính kèm vẫn ôm gọn nội dung, không giãn full maxWidth',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final now = DateTime.now();
        final project = ProjectWorkspace(
          id: 'muop-agent',
          name: 'muop-agent',
          path: '/work/muop-agent',
          sessionCount: 1,
          runningCount: 0,
        );
        final session = ConversationSession(
          id: 'sess-img',
          title: 'Ảnh ngắn',
          source: 'claude-cli',
          projectName: 'muop-agent',
          projectPath: '/work/muop-agent',
          status: AgentStatus.completed,
          currentPhase: AgentWorkflowPhase.completed,
          createdAt: now,
          updatedAt: now,
          totalInputTokens: 0,
          totalOutputTokens: 0,
          totalCacheTokens: 0,
          steps: [
            AgentStep(
              stepIndex: 0,
              source: 'USER_EXPLICIT',
              type: 'USER_INPUT',
              status: 'DONE',
              createdAt: now,
              content: 'Nó vẫn nằm ở phía user sửa chưa',
              imageCount: 1,
              imageUrls: const ['/api/chat/attachment?path=/tmp/test.png'],
              thinking: '',
              toolCalls: const [],
              inputTokens: 11,
              outputTokens: 0,
              cacheReadTokens: 0,
              agentName: 'user',
              phase: AgentWorkflowPhase.completed,
              vietnameseTitle: 'Yêu cầu của người dùng',
              vietnameseDetail: '',
            ),
          ],
          filesTouched: const [],
          commandsRun: const [],
          subagentLanes: const [],
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: _buildCanvas(session: session, project: project),
            ),
          ),
        );
        await tester.pump();

        final bubbleSize = tester.getSize(
          find.byKey(const Key('chat-user-bubble')),
        );
        // Trước khi sửa: Align(centerRight) kéo giãn bong bóng ra 660px dù nội dung rất ngắn
        // (test font có độ rộng ký tự lớn nên câu 31 ký tự + padding ≈ 479px < 520px < 660px)
        expect(bubbleSize.width, lessThan(520));
      },
    );
  });

  group('Tab Tệp đã cập nhật (Git Changes + Commit + Token dự án)', () {
    testWidgets(
      'hiển thị đúng git changes, token dự án, viết message và commit tức thì rồi đối soát GET',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final commitCompleter = Completer<GitCommitCreateResponse>();
        final repo = _FakeServerFilesRepo(
          gitStatus: const ServerGitStatus(
            ok: true,
            isRepo: true,
            repoRoot: '/work/muop-agent',
            branch: 'feat/tokens',
            kinds: {
              '/work/muop-agent/lib/main.dart': 'modified',
              '/work/muop-agent/lib/new_chip.dart': 'created',
              '/work/muop-agent/lib/old.dart': 'deleted',
            },
            changes: [
              GitFileChange(
                path: '/work/muop-agent/lib/main.dart',
                relativePath: 'lib/main.dart',
                status: 'modified',
                addedLines: 24,
                removedLines: 6,
              ),
              GitFileChange(
                path: '/work/muop-agent/lib/new_chip.dart',
                relativePath: 'lib/new_chip.dart',
                status: 'created',
                addedLines: 88,
                removedLines: 0,
              ),
              GitFileChange(
                path: '/work/muop-agent/lib/old.dart',
                relativePath: 'lib/old.dart',
                status: 'deleted',
                addedLines: 0,
                removedLines: 40,
              ),
            ],
            totalAddedLines: 112,
            totalRemovedLines: 46,
          ),
          commitCompleter: commitCompleter,
        );

        var committedCallbackCount = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ServerFileBrowserSheetView(
                serverAddress: 'http://127.0.0.1:8787',
                initialPath: '/work/muop-agent',
                projects: const [],
                sessionFiles: const [],
                initialTab: 1,
                projectTotalInputTokens: 250000,
                projectTotalOutputTokens: 32500,
                repository: repo,
                onGitCommitted: () => committedCallbackCount += 1,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Hiển thị header Git changes + nhánh + token toàn dự án
        expect(find.text('3 tệp thay đổi (Git)'), findsOneWidget);
        expect(find.text('feat/tokens'), findsOneWidget);
        expect(
          find.byKey(const Key('changes-tab-project-tokens')),
          findsOneWidget,
        );
        expect(find.text('In 250k'), findsOneWidget);
        expect(find.text('Out 33k'), findsOneWidget);
        expect(find.text('main.dart'), findsOneWidget);
        expect(find.text('new_chip.dart'), findsOneWidget);
        expect(find.text('old.dart'), findsOneWidget);
        expect(find.text('NEW'), findsOneWidget);
        expect(find.text('MOD'), findsOneWidget);
        expect(find.text('DEL'), findsOneWidget);

        // Nút commit ban đầu bị khóa khi chưa nhập message
        final submitBtn = find.byKey(const Key('git-commit-submit-btn'));
        expect(submitBtn, findsOneWidget);
        await tester.tap(submitBtn);
        await tester.pump();
        expect(repo.committedMessages, isEmpty);

        // Nhập commit message rồi bấm Commit tất cả
        await tester.enterText(
          find.byKey(const Key('git-commit-message-field')),
          'feat: add token chips and git commit UI',
        );
        await tester.pump();

        final fetchBeforeCommit = repo.fetchGitStatusCalls;
        await tester.tap(submitBtn);
        await tester.pump();

        // Phản hồi tức thì trong 1 khung hình: hiện "Đang commit…"
        expect(find.text('Đang commit…'), findsOneWidget);
        expect(repo.committedMessages, [
          'feat: add token chips and git commit UI',
        ]);

        // Giả lập server commit xong và git working tree trở về sạch
        repo.gitStatus = const ServerGitStatus(
          ok: true,
          isRepo: true,
          repoRoot: '/work/muop-agent',
          branch: 'feat/tokens',
          kinds: {},
          changes: [],
          totalAddedLines: 0,
          totalRemovedLines: 0,
        );
        commitCompleter.complete(
          const GitCommitCreateResponse(
            ok: true,
            message: 'Đã commit thành công 3 tệp (9f8e7d6)',
            commitHash: '9f8e7d6',
            branch: 'feat/tokens',
            committedFiles: 3,
          ),
        );
        await tester.pumpAndSettle();

        // Đã đối soát GET, hiện thông báo thành công, gọi callback và hiện trạng thái sạch
        expect(repo.fetchGitStatusCalls, greaterThan(fetchBeforeCommit));
        expect(committedCallbackCount, 1);
        expect(find.byKey(const Key('git-commit-success')), findsOneWidget);
        expect(
          find.text('Đã commit thành công 3 tệp (9f8e7d6)'),
          findsOneWidget,
        );
        expect(find.byKey(const Key('git-clean-empty-state')), findsOneWidget);
      },
    );

    testWidgets(
      'khi git commit báo lỗi: tắt trạng thái bận, hiện lỗi tiếng Việt và không mất danh sách file',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final repo = _FakeServerFilesRepo(
          gitStatus: const ServerGitStatus(
            ok: true,
            isRepo: true,
            repoRoot: '/work/muop-agent',
            branch: 'main',
            kinds: {'/work/muop-agent/a.dart': 'modified'},
            changes: [
              GitFileChange(
                path: '/work/muop-agent/lib/a.dart',
                relativePath: 'lib/a.dart',
                status: 'modified',
                addedLines: 5,
                removedLines: 1,
              ),
            ],
            totalAddedLines: 5,
            totalRemovedLines: 1,
          ),
          commitResponse: const GitCommitCreateResponse(
            ok: false,
            message: 'Lỗi khi chạy git commit: pre-commit hook failed',
            error: 'GitCommitFailed',
          ),
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ServerFileBrowserSheetView(
                serverAddress: 'http://127.0.0.1:8787',
                initialPath: '/work/muop-agent',
                projects: const [],
                sessionFiles: const [],
                initialTab: 1,
                repository: repo,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const Key('git-commit-message-field')),
          'fix: test hook fail',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('git-commit-submit-btn')));
        await tester.pumpAndSettle();

        expect(find.text('Đang commit…'), findsNothing);
        expect(find.byKey(const Key('git-commit-error')), findsOneWidget);
        expect(
          find.text('Lỗi khi chạy git commit: pre-commit hook failed'),
          findsOneWidget,
        );
        expect(find.text('a.dart'), findsOneWidget);
      },
    );
  });
}
