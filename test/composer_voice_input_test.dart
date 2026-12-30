import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/asr/domain/asr_entities.dart';
import 'package:muop_agent/features/asr/domain/asr_repository.dart';
import 'package:muop_agent/features/asr/domain/voice_recorder.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

class _FakeAsrRepository implements AsrRepository {
  final statusCtrl = StreamController<AsrStatus>.broadcast();
  final partialCtrl = StreamController<AsrPartialEvent>.broadcast();
  final finalCtrl = StreamController<AsrFinalEvent>.broadcast();

  AsrStatus currentStatus = const AsrStatus(
    language: 'vi',
    languageLabel: 'Tiếng Việt',
    ready: true,
    vadInstalled: true,
    downloading: false,
    downloadLanguage: '',
    downloadStage: '',
    downloadProgress: 1.0,
    downloadedBytes: 0,
    totalBytes: 0,
    error: '',
    sampleRate: 16000,
    models: [
      AsrModelInfo(
        code: 'vi',
        label: 'Tiếng Việt',
        fileName: 'vi.tzf',
        sizeMb: 35.1,
        installed: true,
      ),
    ],
  );

  Completer<AsrStartResult>? pendingStart;
  Completer<AsrStopResult>? pendingStop;
  AsrStartResult startResult = const AsrStartResult(
    ok: true,
    sessionId: 'sess-1',
    language: 'vi',
    sampleRate: 16000,
  );
  AsrStopResult stopResult = const AsrStopResult(
    ok: true,
    sessionId: 'sess-1',
    text: 'Xin chào Mướp Agent.',
  );

  int downloadCalls = 0;
  int cancelCalls = 0;
  final List<Uint8List> sentChunks = [];

  @override
  Stream<AsrStatus> get statusStream => statusCtrl.stream;

  @override
  Stream<AsrPartialEvent> get partialStream => partialCtrl.stream;

  @override
  Stream<AsrFinalEvent> get finalStream => finalCtrl.stream;

  @override
  Future<AsrStatus?> fetchStatus(String serverAddress) async => currentStatus;

  @override
  Future<({bool ok, String error, AsrStatus? status})> downloadModel(
    String serverAddress, {
    String? language,
  }) async {
    downloadCalls++;
    currentStatus = const AsrStatus(
      language: 'vi',
      languageLabel: 'Tiếng Việt',
      ready: false,
      vadInstalled: false,
      downloading: true,
      downloadLanguage: 'vi',
      downloadStage: 'Đang tải mô hình TinyASR (Tiếng Việt)…',
      downloadProgress: 0.42,
      downloadedBytes: 15000000,
      totalBytes: 36000000,
      error: '',
      sampleRate: 16000,
      models: [],
    );
    statusCtrl.add(currentStatus);
    return (ok: true, error: '', status: currentStatus);
  }

  @override
  Future<({bool ok, String error, AsrStatus? status})> setLanguage(
    String serverAddress,
    String language,
  ) async {
    return (ok: true, error: '', status: currentStatus);
  }

  @override
  Future<AsrStartResult> startSession({String? language}) {
    if (pendingStart != null) return pendingStart!.future;
    return Future.value(startResult);
  }

  @override
  void sendAudioChunk(String sessionId, Uint8List pcm16Bytes) {
    sentChunks.add(pcm16Bytes);
  }

  @override
  Future<AsrStopResult> stopSession(String sessionId) {
    if (pendingStop != null) return pendingStop!.future;
    return Future.value(stopResult);
  }

  @override
  void cancelSession(String sessionId) {
    cancelCalls++;
  }

  Future<void> close() async {
    await statusCtrl.close();
    await partialCtrl.close();
    await finalCtrl.close();
  }
}

class _FakeVoiceRecorder implements VoiceAudioRecorder {
  StreamController<Uint8List>? _ctrl;
  Object? startError;
  int startCount = 0;
  int stopCount = 0;

  void emitPcm(Uint8List bytes) {
    _ctrl?.add(bytes);
  }

  @override
  Future<Stream<Uint8List>> start({int sampleRate = 16000, int channels = 1}) async {
    startCount++;
    if (startError != null) throw startError!;
    _ctrl = StreamController<Uint8List>();
    return _ctrl!.stream;
  }

  @override
  Future<void> stop() async {
    stopCount++;
    final ctrl = _ctrl;
    _ctrl = null;
    if (ctrl != null && !ctrl.isClosed) {
      unawaited(ctrl.close());
    }
  }

  @override
  Future<void> dispose() => stop();
}

void main() {
  ConversationSession sampleSession() => ConversationSession(
    id: 'cid-voice-1',
    title: 'Voice Composer Test',
    createdAt: DateTime(2026, 12, 31, 1),
    updatedAt: DateTime(2026, 12, 31, 1),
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

  Future<void> pumpComposer(
    WidgetTester tester, {
    required _FakeAsrRepository repo,
    required _FakeVoiceRecorder recorder,
    Size size = const Size(1280, 800),
    String? syncBlockedReason,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(repo.close);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          seedColor: const Color(0xFF4C8DFF),
          brightness: Brightness.dark,
        ),
        home: Scaffold(
          body: ChatCanvasView(
            session: sampleSession(),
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
            serverBaseUrl: 'http://127.0.0.1:8787',
            syncBlockedReason: syncBlockedReason,
            asrRepository: repo,
            voiceRecorder: recorder,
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
    await tester.pump(const Duration(milliseconds: 250));
  }

  testWidgets(
    'bấm micro phản hồi ngay, nhận chữ trực tiếp và hoàn tất chèn vào chatbox textfield',
    (tester) async {
      final repo = _FakeAsrRepository();
      final recorder = _FakeVoiceRecorder();
      repo.pendingStart = Completer<AsrStartResult>();
      repo.pendingStop = Completer<AsrStopResult>();

      await pumpComposer(tester, repo: repo, recorder: recorder);

      final textFieldFinder = find.byKey(const Key('composer-text-field'));
      final micFinder = find.byKey(const Key('composer-mic-button'));
      expect(micFinder, findsOneWidget);

      // Gõ sẵn chữ trước để kiểm tra chèn đúng tại vị trí con trỏ.
      await tester.enterText(textFieldFinder, 'Ghi chú:');
      await tester.pump();

      // 1. Bấm micro -> phản hồi ngay trong khung hình đầu (Đang bật micro…).
      await tester.tap(micFinder);
      await tester.pump();
      expect(find.byKey(const Key('composer-mic-spinner')), findsOneWidget);
      expect(find.text('Đang bật micro…'), findsOneWidget);

      // 2. Server xác nhận bắt đầu phiên -> chuyển sang Đang nghe.
      repo.pendingStart!.complete(repo.startResult);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(recorder.startCount, 1);
      expect(find.textContaining('Đang nghe (Tiếng Việt)'), findsOneWidget);

      // 3. Gửi chunk âm thanh và nhận partial từ TinyASR -> hiện ngay trong TextField.
      recorder.emitPcm(Uint8List.fromList([0, 16, 0, 16, 0, 16, 0, 16]));
      await tester.pump();
      expect(repo.sentChunks.length, 1);

      repo.partialCtrl.add(
        const AsrPartialEvent(
          sessionId: 'sess-1',
          committed: '',
          partial: 'xin chào',
          text: 'xin chào',
        ),
      );
      await tester.pump();
      expect(
        tester.widget<TextField>(textFieldFinder).controller!.text,
        'Ghi chú: xin chào',
      );

      // 4. Bấm Xong -> hiện Đang hoàn tất ngay, chờ second-pass trả kết quả có dấu câu.
      await tester.tap(find.byKey(const Key('composer-voice-done-button')));
      await tester.pump();
      expect(find.text('Đang hoàn tất nhận dạng TinyASR…'), findsOneWidget);
      await tester.pump();
      expect(recorder.stopCount, 1);

      repo.pendingStop!.complete(
        const AsrStopResult(
          ok: true,
          sessionId: 'sess-1',
          text: 'Xin chào Mướp Agent.',
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(
        tester.widget<TextField>(textFieldFinder).controller!.text,
        'Ghi chú: Xin chào Mướp Agent.',
      );
      expect(find.byKey(const Key('composer-voice-banner')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('bấm Hủy khi đang ghi âm khôi phục nguyên văn bản cũ trong chatbox', (
    tester,
  ) async {
    final repo = _FakeAsrRepository();
    final recorder = _FakeVoiceRecorder();

    await pumpComposer(tester, repo: repo, recorder: recorder);

    final textFieldFinder = find.byKey(const Key('composer-text-field'));
    await tester.enterText(textFieldFinder, 'Nội dung ban đầu');
    await tester.pump();

    await tester.tap(find.byKey(const Key('composer-mic-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    repo.partialCtrl.add(
      const AsrPartialEvent(
        sessionId: 'sess-1',
        committed: 'đoạn nói thử',
        partial: '',
        text: 'đoạn nói thử',
      ),
    );
    await tester.pump();
    expect(
      tester.widget<TextField>(textFieldFinder).controller!.text,
      'Nội dung ban đầu đoạn nói thử',
    );

    await tester.tap(find.byKey(const Key('composer-voice-cancel-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    expect(repo.cancelCalls, 1);
    expect(
      tester.widget<TextField>(textFieldFinder).controller!.text,
      'Nội dung ban đầu',
    );
    expect(find.byKey(const Key('composer-voice-banner')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'chưa tải mô hình TinyASR hiện banner tại chỗ (không dialog) và bấm Tải mô hình hiện tiến độ',
    (tester) async {
      final repo = _FakeAsrRepository()
        ..currentStatus = const AsrStatus(
          language: 'vi',
          languageLabel: 'Tiếng Việt',
          ready: false,
          vadInstalled: false,
          downloading: false,
          downloadLanguage: '',
          downloadStage: '',
          downloadProgress: 0.0,
          downloadedBytes: 0,
          totalBytes: 0,
          error: '',
          sampleRate: 16000,
          models: [],
        )
        ..startResult = const AsrStartResult(
          ok: false,
          errorCode: 'model_not_installed',
          error: 'Chưa tải mô hình TinyASR (Tiếng Việt).',
        );
      final recorder = _FakeVoiceRecorder();

      await pumpComposer(tester, repo: repo, recorder: recorder);

      await tester.tap(find.byKey(const Key('composer-mic-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.byKey(const Key('composer-voice-banner')), findsOneWidget);
      expect(
        find.byKey(const Key('composer-voice-download-button')),
        findsOneWidget,
      );
      expect(find.byType(AlertDialog), findsNothing);

      await tester.tap(find.byKey(const Key('composer-voice-download-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(repo.downloadCalls, 1);
      expect(find.textContaining('42%'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('lỗi quyền micro không làm kẹt nút và hiện thông báo tiếng Việt', (
    tester,
  ) async {
    final repo = _FakeAsrRepository();
    final recorder = _FakeVoiceRecorder()
      ..startError = Exception('Ứng dụng chưa được cấp quyền sử dụng micro.');

    await pumpComposer(tester, repo: repo, recorder: recorder);

    await tester.tap(find.byKey(const Key('composer-mic-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    expect(find.byKey(const Key('composer-mic-spinner')), findsNothing);
    expect(
      find.text('Ứng dụng chưa được cấp quyền sử dụng micro.'),
      findsOneWidget,
    );
    expect(repo.cancelCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('mobile: nút micro nằm cạnh đính kèm và gửi ở hàng nhập dưới', (
    tester,
  ) async {
    final repo = _FakeAsrRepository();
    final recorder = _FakeVoiceRecorder();

    await pumpComposer(
      tester,
      repo: repo,
      recorder: recorder,
      size: const Size(360, 800),
    );

    final inputRow = find.byKey(const Key('composer-compact-input-row'));
    expect(
      find.descendant(
        of: inputRow,
        matching: find.byKey(const Key('composer-mic-button')),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
}
