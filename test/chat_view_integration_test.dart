import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/network/server_action.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/core/storage/local_config_store.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/agent_map/presentation/agent_map_screen.dart';
import 'package:muop_agent/features/api_docs/data/openapi_fallback_spec.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/chat_repository.dart';
import 'package:muop_agent/features/chat/domain/pending_new_conversation.dart';
import 'package:muop_agent/features/chat/presentation/chat_canvas_view.dart';
import 'package:muop_agent/features/chat/presentation/outgoing_message_bubble.dart';
import 'package:muop_agent/features/connection/domain/connection_repository.dart';
import 'package:muop_agent/features/dashboard/presentation/dashboard_screen.dart';
import 'package:muop_agent/features/interactions/domain/interaction_entities.dart';
import 'package:muop_agent/features/interactions/domain/interactions_repository.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';
import 'package:muop_agent/features/projects/domain/projects_repository.dart';
import 'package:muop_agent/features/server_files/domain/server_file_entities.dart';
import 'package:muop_agent/features/server_files/domain/server_files_repository.dart';
import 'package:muop_agent/features/sessions/data/conversation_sync_controller.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_repository.dart';
import 'package:muop_agent/features/sessions/domain/session_share.dart';
import 'package:muop_agent/features/subagents/data/subagent_repository.dart';

class _Emitted {
  _Emitted(this.event, this.data);
  final String event;
  final dynamic data;
}

class _FakeSocketTransport implements SocketTransport {
  _FakeSocketTransport({bool connected = true}) : _isConnected = connected;

  bool _isConnected;
  final StreamController<bool> _status = StreamController<bool>.broadcast(
    sync: true,
  );
  final StreamController<void> _connect = StreamController<void>.broadcast(
    sync: true,
  );
  final Map<String, StreamController<dynamic>> _events = {};
  final List<_Emitted> emitted = [];
  final List<_Emitted> ackCalls = [];
  Future<dynamic> Function(String event, dynamic data)? onAck;

  @override
  String get connectedBaseUrl => 'http://127.0.0.1:8787';

  @override
  bool get connected => _isConnected;

  @override
  Stream<bool> get statusStream => _status.stream;

  @override
  Stream<void> get connectEvents => _connect.stream;

  @override
  Stream<dynamic> on(String event) => _events
      .putIfAbsent(event, () => StreamController<dynamic>.broadcast(sync: true))
      .stream;

  @override
  void emit(String event, [dynamic data]) {
    if (!_isConnected) return;
    emitted.add(_Emitted(event, data));
  }

  @override
  Future<dynamic> emitWithAck(String event, dynamic data) {
    ackCalls.add(_Emitted(event, data));
    if (!_isConnected) return Future.error('Chưa kết nối tới server');
    final handler = onAck;
    if (handler == null) {
      return Future.value({'ok': false, 'error': 'No handler'});
    }
    return handler(event, data);
  }

  void dispatch(String event, dynamic payload) {
    final c = _events[event];
    if (c != null && !c.isClosed) c.add(payload);
  }

  void setConnected(bool value, {bool emitConnect = true}) {
    _isConnected = value;
    if (!_status.isClosed) _status.add(value);
    if (value && emitConnect && !_connect.isClosed) _connect.add(null);
  }

  Future<void> close() async {
    await _status.close();
    await _connect.close();
    for (final c in _events.values) {
      await c.close();
    }
    _events.clear();
  }
}

class _FakeConnectionRepo implements ConnectionRepository {
  _FakeConnectionRepo(this._transport);
  final _FakeSocketTransport _transport;

  @override
  Stream<bool> get socketConnectionStream => _transport.statusStream;

  @override
  bool get isSocketConnected => _transport.connected;

  @override
  void connectSocket(String address, {bool forceNew = false}) {}

  @override
  void disconnectSocket() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeSessionRepo implements SessionRepository {
  final _summaryListCtrl = StreamController<List<SessionSummary>>.broadcast(
    sync: true,
  );
  final _summaryCtrl = StreamController<SessionSummary>.broadcast(sync: true);
  final _metaCtrl = StreamController<ServerMeta>.broadcast(sync: true);
  final _removedCtrl = StreamController<String>.broadcast(sync: true);

  int fetchSessionDetailCalls = 0;
  int joinConversationCalls = 0;
  int requestSyncCalls = 0;

  Future<ConversationSyncPage?> Function({
    required String address,
    required String syncId,
    String? pageToken,
  })?
  onFetchSyncPage;

  void emitSummaries(List<SessionSummary> list) => _summaryListCtrl.add(list);
  void emitSummary(SessionSummary summary) => _summaryCtrl.add(summary);
  void emitMeta(ServerMeta meta) => _metaCtrl.add(meta);
  void emitRemoved(String id) => _removedCtrl.add(id);

  @override
  Stream<List<ConversationSession>> get sessionsListStream =>
      const Stream.empty();

  @override
  Stream<List<SessionSummary>> get sessionsSummaryListStream =>
      _summaryListCtrl.stream;

  @override
  Stream<SessionSummary> get sessionSummaryStream => _summaryCtrl.stream;

  @override
  Stream<ServerMeta> get metaStream => _metaCtrl.stream;

  @override
  Stream<Map<String, ChatTurnStreamState>> get activeStreamsStream =>
      const Stream.empty();

  @override
  Stream<String> get sessionRemovedStream => _removedCtrl.stream;

  @override
  Stream<ConversationSession> get sessionUpdateStream => const Stream.empty();

  @override
  Stream<void> get quotasChangedStream => const Stream.empty();

  @override
  Stream<ConversationSession> get filesChangeStream => const Stream.empty();

  @override
  void joinConversation(String conversationId) {
    joinConversationCalls++;
  }

  @override
  void leaveConversation(String conversationId) {}

  @override
  Future<List<ConversationSession>?> fetchRemoteSessions(
    String address,
  ) async => const [];

  int fetchRemoteSummariesCalls = 0;
  List<SessionSummary> remoteSummariesToReturn = const [];
  final List<({String conversationId, bool pinned})> pinCalls = [];
  Future<ServerActionResult>? pinResult;
  final List<({int olderThanDays, bool dryRun})> cleanCalls = [];
  Future<CleanOldConversationsResult> Function({
    required int olderThanDays,
    required bool dryRun,
  })?
  onCleanOldConversations;

  @override
  Future<List<SessionSummary>?> fetchRemoteSessionSummaries(
    String address,
  ) async {
    fetchRemoteSummariesCalls++;
    return remoteSummariesToReturn;
  }

  @override
  Future<ConversationSyncPage?> fetchConversationSyncPage({
    required String address,
    required String syncId,
    String? pageToken,
  }) async {
    final fn = onFetchSyncPage;
    if (fn == null) return null;
    return fn(address: address, syncId: syncId, pageToken: pageToken);
  }

  @override
  Future<ServerActionResult> deleteConversation({
    required String address,
    required String conversationId,
  }) async => const ServerActionResult(ok: true);

  @override
  Future<CleanOldConversationsResult> cleanOldConversations({
    required String address,
    int olderThanDays = 30,
    bool dryRun = false,
  }) async {
    cleanCalls.add((olderThanDays: olderThanDays, dryRun: dryRun));
    final fn = onCleanOldConversations;
    if (fn != null) {
      return fn(olderThanDays: olderThanDays, dryRun: dryRun);
    }
    return CleanOldConversationsResult(
      ok: true,
      olderThanDays: olderThanDays,
      dryRun: dryRun,
    );
  }

  @override
  Future<ServerActionResult> setConversationTitle({
    required String address,
    required String conversationId,
    required String title,
  }) async {
    remoteSummariesToReturn = [_summary(conversationId, title)];
    return const ServerActionResult(ok: true);
  }

  @override
  Future<ServerActionResult> setConversationPinned({
    required String address,
    required String conversationId,
    required bool pinned,
  }) async {
    pinCalls.add((conversationId: conversationId, pinned: pinned));
    return pinResult ?? Future.value(const ServerActionResult(ok: true));
  }

  @override
  Future<ServerMeta?> fetchRemoteMeta(String address) async => null;

  @override
  Future<Map<String, ChatTurnStreamState>?> fetchRemoteStreams(
    String address,
  ) async => const {};

  @override
  Future<ConversationSession?> fetchSessionDetail({
    required String address,
    required String sessionId,
  }) async {
    fetchSessionDetailCalls++;
    return null;
  }

  @override
  Future<SessionStepsPageResult?> fetchSessionStepsPage({
    required String address,
    required String sessionId,
    int? beforeStepIndex,
    DateTime? beforeAt,
    int limit = 30,
  }) async => SessionStepsPageResult(
    sessionId: sessionId,
    steps: const [],
    hasMore: false,
    earliestStepIndex: 0,
    totalSteps: 0,
  );

  @override
  Future<SessionSharePage?> fetchSessionSharePage({
    required String address,
    required String sessionId,
    required int fromStep,
    int page = 0,
    int limit = kSharePageSize,
  }) async => null;

  @override
  void requestSync() {
    requestSyncCalls++;
  }

  Future<void> close() async {
    await _summaryListCtrl.close();
    await _summaryCtrl.close();
    await _metaCtrl.close();
    await _removedCtrl.close();
  }
}

class _FakeChatRepo implements ChatRepository {
  final List<({String prompt, String conversationId, String clientMessageId})>
  sendCalls = [];
  final List<String> statusLookupIds = [];
  int stopCalls = 0;

  Future<ChatSendResult> Function({
    required String prompt,
    required String projectPath,
    required String conversationId,
    required String clientMessageId,
  })?
  onSend;

  Future<ChatSendResult> Function(String clientMessageId)? onFetchStatus;

  @override
  Stream<ChatTurnStreamState> get chatStream => const Stream.empty();

  @override
  Future<ChatSendResult> sendRemoteChatPrompt({
    required String address,
    required String prompt,
    required String projectPath,
    String? conversationId,
    String? agentName,
    String? model,
    List<ChatImageAttachment> images = const [],
    String? clientMessageId,
    bool pmMode = false,
  }) async {
    final cid = conversationId ?? '';
    final cmid = clientMessageId ?? '';
    sendCalls.add((prompt: prompt, conversationId: cid, clientMessageId: cmid));
    final fn = onSend;
    if (fn != null) {
      return fn(
        prompt: prompt,
        projectPath: projectPath,
        conversationId: cid,
        clientMessageId: cmid,
      );
    }
    return ChatSendResult(
      ok: true,
      status: ChatSendStatus.accepted,
      clientMessageId: cmid,
      conversationId: cid.isNotEmpty ? cid : 'root-new',
      rootId: cid.isNotEmpty ? cid : 'root-new',
      projectPath: projectPath,
      source: 'claude-cli',
    );
  }

  @override
  Future<ChatSendResult> sendHandoffPrompt({
    required String address,
    required String conversationId,
    required String prompt,
    required String projectPath,
    required String model,
    String? agentName,
    List<ChatImageAttachment> images = const [],
    String? clientMessageId,
  }) => sendRemoteChatPrompt(
    address: address,
    prompt: prompt,
    projectPath: projectPath,
    conversationId: conversationId,
    agentName: agentName,
    model: model,
    images: images,
    clientMessageId: clientMessageId,
  );

  @override
  Future<ChatSendResult> fetchMessageStatus({
    required String address,
    required String clientMessageId,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    statusLookupIds.add(clientMessageId);
    final fn = onFetchStatus;
    if (fn != null) return fn(clientMessageId);
    return ChatSendResult(
      ok: false,
      status: ChatSendStatus.unknown,
      clientMessageId: clientMessageId,
      conversationId: '',
      projectPath: '',
      error: 'Chưa xác định',
    );
  }

  @override
  Future<bool> stopRemoteChatTurn({
    required String address,
    required String conversationId,
  }) async {
    stopCalls++;
    return true;
  }

  @override
  Future<String?> answerRemotePermission({
    required String address,
    required String conversationId,
    required String requestId,
    required bool allow,
  }) async => null;

  @override
  Future<String?> answerRemotePlan({
    required String address,
    required String conversationId,
    required String requestId,
    required String decision,
    String feedback = '',
  }) async => null;
}

class _FakeInteractionsRepo implements InteractionsRepository {
  int fetchRetryStateCalls = 0;

  @override
  Stream<List<RetryDecision>> get retryDecisionStream => const Stream.empty();
  @override
  Stream<List<ScheduledSend>> get scheduleUpdateStream => const Stream.empty();
  @override
  Stream<ScheduleResult> get scheduleResultStream => const Stream.empty();
  @override
  Stream<List<PendingRetry>> get retryUpdateStream => const Stream.empty();

  @override
  Future<({bool ok, String message, PendingRetry? pending})>
  confirmRetryDecision({
    required String address,
    required String conversationId,
    required bool autoRetry,
  }) async => (ok: true, message: '', pending: null);

  @override
  Future<bool> dismissRetryDecision({
    required String address,
    required String conversationId,
  }) async => true;

  @override
  Future<({bool ok, String message, ScheduledSend? item})> scheduleSend({
    required String address,
    required String conversationId,
    required String projectPath,
    required String model,
    required String agentName,
    required String prompt,
    required int delaySeconds,
  }) async => (ok: true, message: '', item: null);

  @override
  Future<bool> cancelScheduledSend({
    required String address,
    required String id,
  }) async => true;

  @override
  Future<bool> cancelRetry({
    required String address,
    required String conversationId,
  }) async => true;

  @override
  Future<({bool ok, String message})> sendRetryNow({
    required String address,
    required String conversationId,
  }) async => (ok: true, message: '');

  @override
  Future<ConversationRetryState?> fetchConversationRetryState({
    required String address,
    required String conversationId,
  }) async {
    fetchRetryStateCalls++;
    return const ConversationRetryState(
      pending: null,
      decision: null,
      schedules: [],
    );
  }

  @override
  Future<ConversationRetryConfig?> fetchRetryConfig({
    required String address,
    required String conversationId,
  }) async => null;

  @override
  Future<({bool ok, String message})> saveRetryConfig({
    required String address,
    required ConversationRetryConfig config,
  }) async => (ok: true, message: '');

  @override
  Future<List<PlanArtifactInfo>> fetchPendingPlans({
    required String address,
    required String conversationId,
  }) async => const [];

  @override
  Future<({bool ok, String message})> submitPlanAction({
    required String address,
    required String conversationId,
    required String fileName,
    required String action,
    String feedback = '',
    String model = '',
  }) async => (ok: true, message: 'OK');

  @override
  Future<List<AIQuestion>> fetchAIQuestions(String conversationId) async =>
      const [];

  @override
  Future<bool> submitAIAnswer(String questionId, String answer) async => true;

  @override
  Future<PendingClaudeInteraction?> fetchPendingClaudeInteraction(
    String conversationId,
  ) async => null;

  @override
  Future<String?> respondClaudeInteraction({
    required String conversationId,
    required String toolUseId,
    required String projectPath,
    required String model,
    required String decision,
    List<Map<String, String>> answers = const [],
    String feedback = '',
  }) async => null;
}

class _FakeProjectsRepo implements ProjectsRepository {
  @override
  Stream<List<ProjectWorkspace>> get projectsUpdateStream =>
      const Stream.empty();

  @override
  Future<List<CustomAgentSpec>?> fetchClaudeExtensions({
    required String address,
    String? projectPath,
    String? accountId,
  }) async => const [];

  @override
  Future<List<CustomAgentSpec>?> fetchMcpTools({
    required String address,
  }) async => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeServerFilesRepo implements ServerFilesRepository {
  @override
  Future<ServerGitStatus> fetchGitStatus({
    required String address,
    required String projectPath,
  }) async => const ServerGitStatus(ok: false, isRepo: false, kinds: {});

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final _t0 = DateTime.utc(2026, 12, 23, 10, 0, 0);

SessionSummary _summary(
  String id,
  String title, {
  String projectName = 'proj-1',
  String projectPath = '/ws/proj-1',
  DateTime? updatedAt,
  bool isRunning = false,
}) {
  return SessionSummary(
    id: id,
    title: title,
    createdAt: _t0,
    updatedAt: updatedAt ?? _t0,
    status: isRunning ? AgentStatus.running : AgentStatus.completed,
    currentPhase: AgentWorkflowPhase.completed,
    projectName: projectName,
    projectPath: projectPath,
    source: 'claude-cli',
    isRunning: isRunning,
  );
}

AgentStep _step(
  int index, {
  required String stepId,
  required String type,
  required String content,
  String clientMessageId = '',
}) {
  return AgentStep(
    stepIndex: index,
    stepId: stepId,
    clientMessageId: clientMessageId,
    source: type == 'USER_INPUT' ? 'USER_EXPLICIT' : 'MODEL',
    type: type,
    status: 'DONE',
    createdAt: _t0.add(Duration(seconds: index + 1)),
    content: content,
    thinking: '',
    toolCalls: const [],
    inputTokens: 5,
    outputTokens: 10,
    cacheReadTokens: 0,
    agentName: type == 'USER_INPUT' ? 'user' : 'Coordinator',
    phase: AgentWorkflowPhase.completed,
    vietnameseTitle: type == 'USER_INPUT' ? 'Yêu cầu' : 'Phản hồi',
    vietnameseDetail: '',
  );
}

ConversationSession _metaSession(String id, String title) =>
    _summary(id, title).toMetadataSession();

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('chat_view_integration_');
    LocalConfigStore.testDirectoryOverride = tempDir;
  });

  tearDown(() async {
    LocalConfigStore.resetForTest();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<
    ({
      _FakeSocketTransport transport,
      _FakeSessionRepo sessionsRepo,
      _FakeChatRepo chatRepo,
      _FakeInteractionsRepo interactionsRepo,
      ConversationSyncController syncController,
    })
  >
  pumpDashboard(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1400, 960);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final transport = _FakeSocketTransport(connected: true);
    final sessionsRepo = _FakeSessionRepo();
    final chatRepo = _FakeChatRepo();
    final interactionsRepo = _FakeInteractionsRepo();
    final syncController = ConversationSyncController(
      gateway: transport,
      serverAddress: 'http://127.0.0.1:8787',
      sessionRepository: sessionsRepo,
      streamFlushInterval: Duration.zero,
    );

    addTearDown(() async {
      syncController.dispose();
      await transport.close();
      await sessionsRepo.close();
    });

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: buildAppTheme(
            seedColor: const Color(0xFF00897B),
            brightness: Brightness.dark,
          ),
          home: DashboardScreenView(
            serverAddress: 'http://127.0.0.1:8787',
            isDarkMode: true,
            onToggleTheme: () {},
            seedColor: const Color(0xFF00897B),
            onSeedColorChanged: (_) {},
            socketTransport: transport,
            sessionRepository: sessionsRepo,
            chatRepository: chatRepo,
            connectionRepository: _FakeConnectionRepo(transport),
            interactionsRepository: interactionsRepo,
            projectsRepository: _FakeProjectsRepo(),
            serverFilesRepository: _FakeServerFilesRepo(),
            syncController: syncController,
            enableSetupCheck: false,
            enableInitialQuotaFetch: false,
          ),
        ),
      ),
    );
    await tester.pump();
    sessionsRepo.emitMeta(
      const ServerMeta(
        hostname: 'test-host',
        lanIps: ['127.0.0.1'],
        port: 8787,
        workspaceRoot: '/ws',
        homeDir: '/home/test',
        modelLabels: {'claude-cli:claude-sonnet-5-5': 'Sonnet 5.5'},
        modelContextLimits: {'claude-cli:claude-sonnet-5-5': 200000},
        projects: [
          ProjectWorkspace(
            id: 'proj-1',
            name: 'proj-1',
            path: '/ws/proj-1',
            sessionCount: 2,
            runningCount: 0,
          ),
        ],
        availableModels: ['claude-cli:claude-sonnet-5-5'],
      ),
    );
    await tester.pump();

    return (
      transport: transport,
      sessionsRepo: sessionsRepo,
      chatRepo: chatRepo,
      interactionsRepo: interactionsRepo,
      syncController: syncController,
    );
  }

  testWidgets(
    'tự chọn hội thoại A, đồng bộ qua room, reconnect bù delta không gọi fetchSessionDetail',
    (tester) async {
      final env = await pumpDashboard(tester);
      final watchCompleter = Completer<Map<String, dynamic>>();
      var watchCalls = 0;

      env.transport.onAck = (event, data) async {
        final req = Map<String, dynamic>.from(data as Map);
        if (event == 'conversation:watch') {
          watchCalls++;
          if (watchCalls == 1) {
            return watchCompleter.future;
          }
          expect(req['cursor'], '10');
          return {
            'ok': true,
            'rootId': 'conv-A',
            'viewId': req['viewId'],
            'mode': 'delta',
            'throughCursor': '12',
            'syncId': 'sync-A-delta',
          };
        }
        if (event == 'conversation:head') {
          return {
            'ok': true,
            'rootId': 'conv-A',
            'throughCursor': watchCalls == 1 ? '10' : '12',
          };
        }
        return {'ok': true};
      };

      env.sessionsRepo.onFetchSyncPage =
          ({required address, required syncId, String? pageToken}) async {
            if (syncId == 'sync-A-latest') {
              return ConversationSyncPage(
                ok: true,
                rootId: 'conv-A',
                mode: 'latest',
                throughCursor: '10',
                upserts: [
                  _step(0, stepId: 's0', type: 'USER_INPUT', content: 'Hỏi A'),
                  _step(
                    1,
                    stepId: 's1',
                    type: 'PLANNER_RESPONSE',
                    content: 'Trả lời A v1',
                  ),
                ],
                session: _metaSession('conv-A', 'Hội thoại A'),
                stream: null,
                hasStream: true,
                hasMore: false,
              );
            }
            if (syncId == 'sync-A-delta') {
              return ConversationSyncPage(
                ok: true,
                rootId: 'conv-A',
                mode: 'delta',
                throughCursor: '12',
                upserts: [
                  _step(
                    1,
                    stepId: 's1',
                    type: 'PLANNER_RESPONSE',
                    content: 'Trả lời A v2',
                  ),
                ],
                session: _metaSession('conv-A', 'Hội thoại A'),
                hasMore: false,
              );
            }
            return null;
          };

      env.sessionsRepo.emitSummaries([
        _summary('conv-A', 'Hội thoại A'),
        _summary(
          'conv-B',
          'Hội thoại B',
          updatedAt: _t0.subtract(const Duration(minutes: 1)),
        ),
      ]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Đang tải: composer phải bị khóa với nhãn "Đang tải hội thoại…"
      expect(find.byKey(const Key('composer-blocked')), findsOneWidget);
      expect(find.text('Đang tải hội thoại…'), findsOneWidget);
      expect(env.sessionsRepo.fetchSessionDetailCalls, 0);
      expect(env.sessionsRepo.joinConversationCalls, 0);

      // Hoàn tất watch ACK cho A
      final firstWatchReq =
          env.transport.ackCalls
                  .firstWhere((c) => c.event == 'conversation:watch')
                  .data
              as Map;
      watchCompleter.complete({
        'ok': true,
        'rootId': 'conv-A',
        'viewId': firstWatchReq['viewId'],
        'mode': 'latest',
        'throughCursor': '10',
        'syncId': 'sync-A-latest',
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byKey(const Key('composer-blocked')), findsNothing);
      expect(find.text('Trả lời A v1'), findsOneWidget);

      // session:summary cho B chỉ cập nhật sidebar, không đổi lựa chọn A
      env.sessionsRepo.emitSummary(
        _summary(
          'conv-B',
          'Hội thoại B đã đổi tên',
          updatedAt: _t0.add(const Duration(minutes: 5)),
        ),
      );
      await tester.pump();
      expect(find.text('Hội thoại B đã đổi tên'), findsOneWidget);
      expect(find.text('Trả lời A v1'), findsOneWidget);

      // Mất mạng: giữ nội dung A, khóa ngay "Mất kết nối"
      env.transport.setConnected(false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Trả lời A v1'), findsOneWidget);
      expect(find.text('Mất kết nối'), findsOneWidget);

      // Nối lại mạng: đồng bộ bù delta từ cursor "10", 0 lần fetchSessionDetail
      env.transport.setConnected(true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      expect(env.sessionsRepo.fetchSessionDetailCalls, 0);
      expect(find.byKey(const Key('composer-blocked')), findsNothing);
      expect(find.text('Trả lời A v2'), findsOneWidget);
      expect(find.text('Trả lời A v1'), findsNothing);
    },
  );

  testWidgets(
    'A → B → A khi ACK cũ về trễ không ghi đè lựa chọn mới và unwatch đúng viewId',
    (tester) async {
      final env = await pumpDashboard(tester);
      final watchCompleters = <String, Completer<Map<String, dynamic>>>{};

      env.transport.onAck = (event, data) {
        final req = Map<String, dynamic>.from(data as Map);
        if (event == 'conversation:watch') {
          final viewId = '${req['viewId']}';
          final c = Completer<Map<String, dynamic>>();
          watchCompleters[viewId] = c;
          return c.future;
        }
        if (event == 'conversation:head') {
          return Future.value({
            'ok': true,
            'rootId': req['rootId'],
            'throughCursor': '5',
          });
        }
        return Future.value({'ok': true});
      };

      env.sessionsRepo.onFetchSyncPage =
          ({required address, required syncId, String? pageToken}) async {
            final isA = syncId.contains('A');
            final root = isA ? 'conv-A' : 'conv-B';
            return ConversationSyncPage(
              ok: true,
              rootId: root,
              mode: 'latest',
              throughCursor: '5',
              upserts: [
                _step(
                  0,
                  stepId: '$root-s0',
                  type: 'USER_INPUT',
                  content: 'Nội dung $root',
                ),
              ],
              session: _metaSession(root, 'Tiêu đề $root'),
              hasMore: false,
            );
          };

      // Mở A → bấm B → bấm lại A trước khi ACK cũ về
      unawaited(env.syncController.openConversation('conv-A'));
      await tester.pump();
      final viewA1 =
          (env.transport.ackCalls.last.data as Map)['viewId'] as String;

      unawaited(env.syncController.openConversation('conv-B'));
      await tester.pump();
      final viewB =
          (env.transport.ackCalls.last.data as Map)['viewId'] as String;

      unawaited(env.syncController.openConversation('conv-A'));
      await tester.pump();
      final viewA2 =
          (env.transport.ackCalls.last.data as Map)['viewId'] as String;

      expect(viewA1, isNot(viewA2));
      final unwatches = env.transport.emitted
          .where((e) => e.event == 'conversation:unwatch')
          .map((e) => (e.data as Map)['viewId'])
          .toList();
      expect(unwatches, containsAll([viewA1, viewB]));

      // ACK cũ của B và A1 về sau A2 đều bị bỏ qua
      watchCompleters[viewA2]!.complete({
        'ok': true,
        'rootId': 'conv-A',
        'viewId': viewA2,
        'mode': 'latest',
        'throughCursor': '5',
        'syncId': 'sync-A-2',
      });
      watchCompleters[viewB]!.complete({
        'ok': true,
        'rootId': 'conv-B',
        'viewId': viewB,
        'mode': 'latest',
        'throughCursor': '5',
        'syncId': 'sync-B',
      });
      watchCompleters[viewA1]!.complete({
        'ok': true,
        'rootId': 'conv-A',
        'viewId': viewA1,
        'mode': 'latest',
        'throughCursor': '5',
        'syncId': 'sync-A-1',
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(env.syncController.rootId, 'conv-A');
      expect(env.syncController.state.viewId, viewA2);
      expect(env.syncController.canInteract, isTrue);
    },
  );

  testWidgets(
    'chat mới giữ bong bóng khi AI stream trước bước USER_INPUT, kể cả sau retry',
    (tester) async {
      final env = await pumpDashboard(tester);

      env.transport.onAck = (event, data) async {
        final req = Map<String, dynamic>.from(data as Map);
        if (event == 'conversation:watch') {
          return {
            'ok': true,
            'rootId': req['conversationId'],
            'viewId': req['viewId'],
            'mode': 'latest',
            'throughCursor': '1',
            'syncId': 'sync-${req['conversationId']}',
          };
        }
        if (event == 'conversation:head') {
          return {'ok': true, 'rootId': req['rootId'], 'throughCursor': '1'};
        }
        return {'ok': true};
      };

      env.sessionsRepo.onFetchSyncPage =
          ({required address, required syncId, String? pageToken}) async {
            final root = syncId.replaceFirst('sync-', '');
            return ConversationSyncPage(
              ok: true,
              rootId: root,
              mode: 'latest',
              throughCursor: '1',
              upserts: const [],
              session: _metaSession(root, 'Chat mới'),
              hasMore: false,
            );
          };

      env.sessionsRepo.emitSummaries([_summary('conv-A', 'Hội thoại A')]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      // Bấm nút Tạo cuộc hội thoại mới
      await tester.tap(find.byTooltip('New Conversation').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      // Rời room cũ, chat trắng không gọi watch mới
      expect(
        env.transport.emitted.any((e) => e.event == 'conversation:unwatch'),
        isTrue,
      );
      expect(env.syncController.phase, ConversationSyncPhase.blank);

      final sendCompleter1 = Completer<ChatSendResult>();
      env.chatRepo.onSend = ({
        required prompt,
        required projectPath,
        required conversationId,
        required clientMessageId,
      }) => sendCompleter1.future;

      await tester.enterText(
        find.byKey(const Key('composer-text-field')),
        'Xin chào từ chat trắng',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('composer-send-button')));
      await tester.pump();

      // Khung hình đầu: hiện widget tạm "Đang gửi…"
      expect(find.byType(OutgoingMessageBubble), findsOneWidget);
      expect(find.text('Đang gửi…'), findsOneWidget);
      expect(env.chatRepo.sendCalls.length, 1);
      final firstClientId = env.chatRepo.sendCalls.first.clientMessageId;
      expect(firstClientId, isNotEmpty);

      // Event summary khác có cùng nội dung prompt KHÔNG được kéo chat trắng sang room khác
      env.sessionsRepo.emitSummary(
        _summary(
          'conv-unrelated',
          'Xin chào từ chat trắng',
          updatedAt: _t0.add(const Duration(minutes: 10)),
        ),
      );
      await tester.pump();
      expect(env.syncController.phase, ConversationSyncPhase.blank);

      // Server trả lỗi xác định (failed): giữ widget lỗi + nút Thử lại cùng mã
      sendCompleter1.complete(
        ChatSendResult(
          ok: false,
          status: ChatSendStatus.failed,
          clientMessageId: firstClientId,
          conversationId: '',
          projectPath: '/ws/proj-1',
          error: 'Lỗi khởi chạy',
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.byType(OutgoingMessageBubble), findsOneWidget);
      expect(find.byKey(const Key('outgoing-retry')), findsOneWidget);

      // Bấm Thử lại: dùng lại ĐÚNG clientMessageId, giữ tin tới khi có bước thật
      final sendCompleter2 = Completer<ChatSendResult>();
      env.chatRepo.onSend = ({
        required prompt,
        required projectPath,
        required conversationId,
        required clientMessageId,
      }) => sendCompleter2.future;

      await tester.tap(find.byKey(const Key('outgoing-retry')));
      await tester.pump();
      expect(env.chatRepo.sendCalls.length, 2);
      expect(env.chatRepo.sendCalls[1].clientMessageId, firstClientId);

      sendCompleter2.complete(
        ChatSendResult(
          ok: true,
          status: ChatSendStatus.accepted,
          clientMessageId: firstClientId,
          conversationId: 'root-created',
          rootId: 'root-created',
          projectPath: '/ws/proj-1',
          source: 'claude-cli',
        ),
      );
      await tester.pump();

      // Khung hình kế tiếp sau accepted: vẫn giữ tin bên phía user với trạng thái "Đã gửi"
      expect(find.byType(OutgoingMessageBubble), findsOneWidget);
      expect(find.text('Đã gửi'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 300));
      expect(env.syncController.rootId, 'root-created');
      expect(env.syncController.canInteract, isTrue);

      // Stream đến trước bước người dùng trong lịch sử.
      env.transport.dispatch('conversation:stream', {
        'rootId': 'root-created',
        'turnId': 'turn-1',
        'streamSeq': 1,
        'stream': {
          'conversationId': 'root-created',
          'projectPath': '/ws/proj-1',
          'streamingText': 'Đang trả lời...',
          'isRunning': true,
        },
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(OutgoingMessageBubble), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(ChatCanvasView),
          matching: find.text('Xin chào từ chat trắng'),
        ),
        findsOneWidget,
      );
      env.transport.dispatch('conversation:update', {
        'rootId': 'root-created',
        'fromCursor': '1',
        'toCursor': '2',
        'upserts': [
          _step(
            0,
            stepId: 'old',
            type: 'USER_INPUT',
            content: 'Khác',
            clientMessageId: 'other',
          ).toJson(),
        ],
      });
      await tester.pump();
      expect(find.byType(OutgoingMessageBubble), findsOneWidget);

      env.transport.dispatch('conversation:update', {
        'rootId': 'root-created',
        'fromCursor': '2',
        'toCursor': '3',
        'upserts': [
          _step(
            1,
            stepId: 'new',
            type: 'USER_INPUT',
            content: 'Xin chào từ chat trắng',
            clientMessageId: firstClientId,
          ).toJson(),
        ],
      });
      await tester.pump();
      expect(
        find.descendant(
          of: find.byType(ChatCanvasView),
          matching: find.text('Xin chào từ chat trắng'),
        ),
        findsOneWidget,
      );
      expect(find.byType(OutgoingMessageBubble), findsNothing);
    },
  );

  testWidgets(
    'Claude /compact thay tin đã gửi bằng một lệnh duy nhất phía trên phản hồi',
    (tester) async {
      final env = await pumpDashboard(tester);
      const root = 'conv-compact';
      env.transport.onAck = (event, data) async => {
        'ok': true,
        'rootId': root,
        'throughCursor': '1',
        if (event == 'conversation:watch') ...{
          'viewId': (data as Map)['viewId'],
          'mode': 'latest',
          'syncId': 'sync-compact',
        },
      };
      env.sessionsRepo.onFetchSyncPage =
          ({required address, required syncId, String? pageToken}) async =>
              ConversationSyncPage(
                ok: true,
                rootId: root,
                mode: 'latest',
                throughCursor: '1',
                upserts: const [],
                session: _metaSession(root, 'Claude'),
                hasMore: false,
              );
      env.sessionsRepo.emitSummaries([_summary(root, 'Claude')]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.enterText(
        find.byKey(const Key('composer-text-field')),
        '/compact',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('composer-send-button')));
      await tester.pump();
      expect(find.byType(OutgoingMessageBubble), findsOneWidget);
      expect(find.text('Đã gửi'), findsOneWidget);

      env.transport.dispatch('conversation:update', {
        'rootId': root,
        'fromCursor': '1',
        'toCursor': '2',
        'upserts': [
          _step(
            0,
            stepId: 'command',
            type: 'USER_INPUT',
            content: '/compact',
            clientMessageId: env.chatRepo.sendCalls.single.clientMessageId,
          ).toJson(),
          _step(
            1,
            stepId: 'result',
            type: 'PLANNER_RESPONSE',
            content: 'Đã nén ngữ cảnh.',
          ).toJson(),
        ],
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byType(OutgoingMessageBubble), findsNothing);
      expect(find.byKey(const Key('chat-user-bubble')), findsOneWidget);
      expect(find.byKey(const Key('chat-ai-card')), findsOneWidget);
      expect(
        tester.getBottomLeft(find.text('/compact')).dy,
        lessThan(tester.getTopLeft(find.text('Đã nén ngữ cảnh.')).dy),
      );
    },
  );

  final echoCases = ValueVariant({
    for (final handoff in [false, true])
      for (final beforeAck in [false, true])
        (handoff: handoff, beforeAck: beforeAck),
  });
  testWidgets(
    'USER_INPUT thiếu mã tin chỉ thay thế một bong bóng tạm, kể cả bàn giao PM và echo trước ACK',
    (tester) async {
      final (:handoff, :beforeAck) = echoCases.currentValue!;
      final env = await pumpDashboard(tester);

      env.transport.onAck = (event, data) async {
        final req = Map<String, dynamic>.from(data as Map);
        if (event == 'conversation:watch') {
          return {
            'ok': true,
            'rootId': req['conversationId'],
            'viewId': req['viewId'],
            'mode': 'latest',
            'throughCursor': '1',
            'syncId': 'sync-${req['conversationId']}',
          };
        }
        if (event == 'conversation:head') {
          return {'ok': true, 'rootId': req['rootId'], 'throughCursor': '1'};
        }
        return {'ok': true};
      };

      env.sessionsRepo.onFetchSyncPage =
          ({required address, required syncId, String? pageToken}) async {
            final root = syncId.replaceFirst('sync-', '');
            return ConversationSyncPage(
              ok: true,
              rootId: root,
              mode: 'latest',
              throughCursor: '1',
              upserts: [
                _step(0, stepId: 's0', type: 'USER_INPUT', content: 'Tin cũ'),
                _step(
                  1,
                  stepId: 's1',
                  type: 'PLANNER_RESPONSE',
                  content: 'Trả lời cũ',
                ),
              ],
              session: _metaSession(root, 'Hội thoại A'),
              hasMore: false,
            );
          };

      env.sessionsRepo.emitSummaries([_summary('conv-A', 'Hội thoại A')]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(env.syncController.rootId, 'conv-A');

      final sendCompleter = Completer<ChatSendResult>();
      env.chatRepo.onSend = ({
        required prompt,
        required projectPath,
        required conversationId,
        required clientMessageId,
      }) => sendCompleter.future;

      await tester.enterText(
        find.byKey(const Key('composer-text-field')),
        'Tin mới thiếu mã',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('composer-send-button')));
      await tester.pump();
      expect(find.byType(OutgoingMessageBubble), findsOneWidget);
      final clientId = env.chatRepo.sendCalls.single.clientMessageId;

      void echo() => env.transport.dispatch('conversation:update', {
        'rootId': 'conv-A',
        'fromCursor': '1',
        'toCursor': '2',
        'upserts': [
          {
            ..._step(
              2,
              stepId: 's2',
              type: 'USER_INPUT',
              content: 'Tin mới thiếu mã',
            ).toJson(),
            if (handoff) ...{
              'pmMode': true,
              'hiddenPmContext': '<muop-pm-context>PM active</muop-pm-context>',
              'content':
                  '<muop-handoff-context version="1" mode="delta">\n'
                  'Các lượt trao đổi mới vừa diễn ra ở conversation gốc sau lần bạn xử lý gần nhất:\n'
                  'Tin cũ\n</muop-handoff-context>\n\nTin mới thiếu mã',
            },
          },
          if (handoff)
            _step(
              3,
              stepId: 's3',
              type: 'PLANNER_RESPONSE',
              content: 'Trả lời mới',
            ).toJson(),
        ],
      });
      if (beforeAck) echo();
      await tester.pump();

      sendCompleter.complete(
        ChatSendResult(
          ok: true,
          status: ChatSendStatus.accepted,
          clientMessageId: clientId,
          conversationId: 'conv-A',
          rootId: 'conv-A',
          projectPath: '/ws/proj-1',
          source: 'claude-cli',
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      if (!beforeAck) {
        expect(find.byType(OutgoingMessageBubble), findsOneWidget);
        echo();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
      }
      if (handoff) {
        expect(find.text('Trả lời mới'), findsOneWidget);
        expect(find.textContaining('Ngữ cảnh tiếp tục'), findsNothing);
      }
      expect(find.byType(OutgoingMessageBubble), findsNothing);
      expect(
        find.descendant(
          of: find.byType(ChatCanvasView),
          matching: find.text('Tin mới thiếu mã'),
        ),
        findsOneWidget,
      );
    },
    variant: echoCases,
  );

  testWidgets(
    'mất ACK (unknown) gỡ bong bóng tạm, hiện thanh kiểm tra trạng thái, và phục hồi mã chờ sau khởi động lại',
    (tester) async {
      // Ghi sẵn một bản ghi tin đầu đang chờ từ phiên trước vào LocalConfigStore (thao tác đĩa chạy qua runAsync)
      await tester.runAsync(() async {
        await LocalConfigStore.writeJson('pending_new_conversations.json', {
          'items': [
            PendingNewConversation(
              draftId: 'draft-prev',
              clientMessageId: 'cm-persisted-1',
              createdAt: DateTime.now(),
              serverAddress: 'http://127.0.0.1:8787',
              projectPath: '/ws/proj-1',
              model: 'claude-cli:claude-sonnet-5-5',
              status: ChatSendStatus.pending,
            ).toJson(),
          ],
        });
      });

      final env = await pumpDashboard(tester);
      env.transport.onAck = (event, data) async {
        final req = Map<String, dynamic>.from(data as Map);
        if (event == 'conversation:watch') {
          return {
            'ok': true,
            'rootId': req['conversationId'],
            'viewId': req['viewId'],
            'mode': 'latest',
            'throughCursor': '1',
            'syncId': 'sync-${req['conversationId']}',
          };
        }
        if (event == 'conversation:head') {
          return {'ok': true, 'rootId': req['rootId'], 'throughCursor': '1'};
        }
        return {'ok': true};
      };
      env.sessionsRepo.onFetchSyncPage =
          ({required address, required syncId, String? pageToken}) async {
            final root = syncId.replaceFirst('sync-', '');
            return ConversationSyncPage(
              ok: true,
              rootId: root,
              mode: 'latest',
              throughCursor: '1',
              upserts: [
                _step(0, stepId: '$root-0', type: 'USER_INPUT', content: 'Hi'),
              ],
              session: _metaSession(root, 'Hội thoại A'),
              hasMore: false,
            );
          };

      for (var i = 0; i < 6 && env.chatRepo.statusLookupIds.isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pump(const Duration(milliseconds: 100));
      // Phục hồi sau khởi động lại: đã gọi GET /api/chat/message-status cho mã đã lưu
      expect(env.chatRepo.statusLookupIds, contains('cm-persisted-1'));

      env.sessionsRepo.emitSummaries([_summary('conv-A', 'Hội thoại A')]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      // Gửi tin bị timeout (status: unknown)
      env.chatRepo.onSend =
          ({
            required prompt,
            required projectPath,
            required conversationId,
            required clientMessageId,
          }) async => ChatSendResult(
            ok: false,
            status: ChatSendStatus.unknown,
            clientMessageId: clientMessageId,
            conversationId: '',
            projectPath: projectPath,
            error: 'Hết thời gian chờ',
          );

      await tester.enterText(
        find.byKey(const Key('composer-text-field')),
        'Tin mất ACK',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('composer-send-button')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      // Gỡ bong bóng tạm, hiện OutgoingStatusBanner kèm nút Kiểm tra lại
      expect(find.byType(OutgoingMessageBubble), findsNothing);
      expect(find.byKey(const Key('outgoing-status-banner')), findsOneWidget);
      expect(find.byKey(const Key('outgoing-recheck')), findsOneWidget);

      // Bấm Kiểm tra lại -> server xác nhận accepted -> gỡ banner ngay
      final sentCmid = env.chatRepo.sendCalls.last.clientMessageId;
      env.chatRepo.onFetchStatus = (id) async => ChatSendResult(
        ok: true,
        status: ChatSendStatus.accepted,
        clientMessageId: id,
        conversationId: 'conv-A',
        rootId: 'conv-A',
        projectPath: '/ws/proj-1',
      );
      await tester.tap(find.byKey(const Key('outgoing-recheck')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(env.chatRepo.statusLookupIds, contains(sentCmid));
      expect(find.byKey(const Key('outgoing-status-banner')), findsNothing);
      expect(find.byType(OutgoingMessageBubble), findsOneWidget);
      expect(find.text('Đã gửi'), findsOneWidget);
    },
  );

  testWidgets(
    'socket trả bước thật trước HTTP ACK gỡ widget tạm và phản hồi muộn không dựng lại',
    (tester) async {
      final env = await pumpDashboard(tester);
      env.transport.onAck = (event, data) async {
        final req = Map<String, dynamic>.from(data as Map);
        if (event == 'conversation:watch') {
          return {
            'ok': true,
            'rootId': 'conv-A',
            'viewId': req['viewId'],
            'mode': 'latest',
            'throughCursor': '1',
            'syncId': 'sync-A',
          };
        }
        if (event == 'conversation:head') {
          return {'ok': true, 'rootId': 'conv-A', 'throughCursor': '1'};
        }
        return {'ok': true};
      };
      env.sessionsRepo.onFetchSyncPage =
          ({required address, required syncId, String? pageToken}) async {
            return ConversationSyncPage(
              ok: true,
              rootId: 'conv-A',
              mode: 'latest',
              throughCursor: '1',
              upserts: [
                _step(0, stepId: 's0', type: 'USER_INPUT', content: 'Cũ'),
              ],
              session: _metaSession('conv-A', 'Hội thoại A'),
              hasMore: false,
            );
          };

      env.sessionsRepo.emitSummaries([_summary('conv-A', 'Hội thoại A')]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      final slowSend = Completer<ChatSendResult>();
      env.chatRepo.onSend = ({
        required prompt,
        required projectPath,
        required conversationId,
        required clientMessageId,
      }) => slowSend.future;

      await tester.enterText(
        find.byKey(const Key('composer-text-field')),
        'Tin đến sớm qua socket',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('composer-send-button')));
      await tester.pump();

      expect(find.byType(OutgoingMessageBubble), findsOneWidget);
      final cmid = env.chatRepo.sendCalls.last.clientMessageId;

      // Bước thật đến qua conversation:update trước khi HTTP send trả về
      env.transport.dispatch('conversation:update', {
        'rootId': 'conv-A',
        'fromCursor': '1',
        'toCursor': '2',
        'upserts': [
          _step(
            1,
            stepId: 's-real-1',
            type: 'USER_INPUT',
            content: 'Tin đến sớm qua socket',
            clientMessageId: cmid,
          ).toJson(),
        ],
        'removedStepIds': const <String>[],
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.byType(OutgoingMessageBubble), findsNothing);
      expect(find.text('Tin đến sớm qua socket'), findsOneWidget);

      // HTTP ACK trễ báo unknown không được dựng lại bong bóng tạm hay banner
      slowSend.complete(
        ChatSendResult(
          ok: false,
          status: ChatSendStatus.unknown,
          clientMessageId: cmid,
          conversationId: '',
          projectPath: '/ws/proj-1',
          error: 'late timeout',
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.byType(OutgoingMessageBubble), findsNothing);
      expect(find.byKey(const Key('outgoing-status-banner')), findsNothing);
      expect(find.text('Tin đến sớm qua socket'), findsOneWidget);
    },
  );

  testWidgets(
    'app resume đồng bộ bù delta từ cursor, hành động ghi bị chặn khi khóa đồng bộ',
    (tester) async {
      final env = await pumpDashboard(tester);
      var watchCount = 0;
      String? resumeCursor;

      env.transport.onAck = (event, data) async {
        final req = Map<String, dynamic>.from(data as Map);
        if (event == 'conversation:watch') {
          watchCount++;
          if (watchCount == 2) {
            resumeCursor = req['cursor'] as String?;
          }
          return {
            'ok': true,
            'rootId': 'conv-A',
            'viewId': req['viewId'],
            'mode': watchCount == 1 ? 'latest' : 'delta',
            'throughCursor': watchCount == 1 ? '20' : '21',
            'syncId': 'sync-A-$watchCount',
          };
        }
        if (event == 'conversation:head') {
          return {
            'ok': true,
            'rootId': 'conv-A',
            'throughCursor': watchCount == 1 ? '20' : '21',
          };
        }
        return {'ok': true};
      };
      env.sessionsRepo.onFetchSyncPage =
          ({required address, required syncId, String? pageToken}) async {
            if (syncId == 'sync-A-1') {
              return ConversationSyncPage(
                ok: true,
                rootId: 'conv-A',
                mode: 'latest',
                throughCursor: '20',
                upserts: [
                  _step(
                    0,
                    stepId: 's0',
                    type: 'USER_INPUT',
                    content: 'Ban đầu',
                  ),
                ],
                session: _metaSession('conv-A', 'Hội thoại A'),
                hasMore: false,
              );
            }
            return ConversationSyncPage(
              ok: true,
              rootId: 'conv-A',
              mode: 'delta',
              throughCursor: '21',
              upserts: [
                _step(
                  1,
                  stepId: 's1',
                  type: 'PLANNER_RESPONSE',
                  content: 'Tin mới sau resume',
                ),
              ],
              session: _metaSession('conv-A', 'Hội thoại A'),
              hasMore: false,
            );
          };

      env.sessionsRepo.emitSummaries([_summary('conv-A', 'Hội thoại A')]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      expect(env.syncController.canInteract, isTrue);

      // Giả lập ứng dụng quay lại từ nền (AppLifecycleState.resumed)
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      expect(resumeCursor, '20');
      expect(env.sessionsRepo.fetchSessionDetailCalls, 0);
      expect(find.text('Tin mới sau resume'), findsOneWidget);

      // Khi mất mạng (khóa): nút gửi bị vô hiệu hóa và không gọi chatRepo.sendRemoteChatPrompt
      env.transport.setConnected(false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      final sendBtn = tester.widget<IconButton>(
        find.byKey(const Key('composer-send-button')),
      );
      expect(sendBtn.onPressed, isNull);
      expect(env.chatRepo.sendCalls, isEmpty);
    },
  );

  test('OpenApiFallbackSpec chứa đầy đủ endpoint sync/message-status và sự kiện Socket.IO room mới', () {
    final doc = OpenApiFallbackSpec.build('http://127.0.0.1:8787');
    final paths = doc.operations
        .map((e) => '${e.method.toUpperCase()} ${e.path}')
        .toSet();
    expect(paths, contains('GET /api/conversation/sync'));
    expect(paths, contains('GET /api/chat/message-status'));
    expect(paths, contains('POST /api/chat/handoff'));
    expect(paths, contains('POST /api/chat/plan/answer'));

    final clientEvents = doc.socketClientEvents.map((e) => e.event).toSet();
    final serverEvents = doc.socketServerEvents.map((e) => e.event).toSet();
    expect(
      clientEvents,
      containsAll([
        'conversation:watch',
        'conversation:head',
        'conversation:unwatch',
      ]),
    );
    expect(
      serverEvents,
      containsAll([
        'session:summary',
        'session:removed',
        'conversation:update',
        'conversation:stream',
      ]),
    );
  });

  testWidgets(
    'session:removed đóng đăng ký hội thoại đang mở và khóa thao tác',
    (tester) async {
      final env = await pumpDashboard(tester);
      env.transport.onAck = (event, data) async {
        final req = Map<String, dynamic>.from(data as Map);
        if (event == 'conversation:watch') {
          return {
            'ok': true,
            'rootId': 'conv-A',
            'viewId': req['viewId'],
            'mode': 'latest',
            'throughCursor': '1',
            'syncId': 'sync-A',
          };
        }
        if (event == 'conversation:head') {
          return {'ok': true, 'rootId': 'conv-A', 'throughCursor': '1'};
        }
        return {'ok': true};
      };
      env.sessionsRepo.onFetchSyncPage =
          ({required address, required syncId, String? pageToken}) async =>
              ConversationSyncPage(
                ok: true,
                rootId: 'conv-A',
                mode: 'latest',
                throughCursor: '1',
                upserts: [
                  _step(0, stepId: 's0', type: 'USER_INPUT', content: 'A'),
                ],
                session: _metaSession('conv-A', 'Hội thoại A'),
                hasMore: false,
              );

      env.sessionsRepo.emitSummaries([_summary('conv-A', 'Hội thoại A')]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(env.syncController.canInteract, isTrue);

      env.sessionsRepo.emitRemoved('conv-A');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(env.syncController.phase, ConversationSyncPhase.closed);
      expect(find.text('Hội thoại đã bị xóa'), findsOneWidget);
    },
  );

  testWidgets(
    'màn phụ AgentMapScreen và SubagentRepository hoạt động với room conversation:update / conversation:stream',
    (tester) async {
      final notifier = ValueNotifier<int>(0);
      addTearDown(notifier.dispose);
      var laneCount = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: AgentMapScreen(
            sessionListenable: notifier,
            sessionReader: () => _metaSession('conv-A', 'A').copyWith(
              subagentLanes: laneCount == 0
                  ? const []
                  : [
                      const SubagentLane(
                        id: 'lane-1',
                        name: 'Worker 1',
                        role: 'frontend',
                        targetRepo: 'muop-agent',
                        status: AgentStatus.completed,
                        currentPhase: AgentWorkflowPhase.completed,
                        currentStepIndex: 1,
                        currentActionText: 'Xong',
                        currentToolName: '',
                        promptBrief: 'Làm T8',
                        steps: [],
                        progress: 1.0,
                        filesModified: [],
                        parentId: 'Coordinator',
                        spawned: true,
                      ),
                    ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Worker 1'), findsNothing);

      laneCount = 1;
      notifier.value++;
      await tester.pump();
      expect(find.text('Worker 1'), findsOneWidget);

      // SubagentRepository giải mã conversation:stream & conversation:update theo rootId
      final repo = const SubagentRepository();
      final streamCtrl = StreamController<dynamic>.broadcast(sync: true);
      final updateCtrl = StreamController<dynamic>.broadcast(sync: true);
      addTearDown(() async {
        await streamCtrl.close();
        await updateCtrl.close();
      });

      final receivedStreams = <ChatTurnStreamState>[];
      final receivedIds = <String>[];
      final sSub = repo
          .watchChatStream(rawStream: streamCtrl.stream)
          .listen(receivedStreams.add);
      final uSub = repo
          .watchSessionUpdateIds(rawStream: updateCtrl.stream)
          .listen(receivedIds.add);
      addTearDown(() async {
        await sSub.cancel();
        await uSub.cancel();
      });

      streamCtrl.add({
        'rootId': 'root-42',
        'turnId': 't1',
        'streamSeq': 1,
        'stream': {
          'conversationId': '',
          'projectPath': '/ws',
          'userPrompt': 'Hi',
          'streamingText': 'Hello',
          'isRunning': true,
          'activeStepType': 'thinking',
          'startedAt': _t0.toIso8601String(),
        },
      });
      updateCtrl.add({'rootId': 'root-42', 'fromCursor': '1', 'toCursor': '2'});

      expect(receivedStreams.length, 1);
      expect(receivedStreams.first.conversationId, 'root-42');
      expect(receivedStreams.first.streamingText, 'Hello');
      expect(receivedIds, ['root-42']);
    },
  );

  testWidgets('Đổi tiêu đề từ sidebar và tải lại danh sách', (tester) async {
    final env = await pumpDashboard(tester);
    env.sessionsRepo.emitSummaries([_summary('conv-a', 'Tên cũ')]);
    Future<void> transition() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
    }

    await transition();
    final before = env.sessionsRepo.fetchRemoteSummariesCalls;
    await tester.tap(find.byKey(const Key('sidebar-session-menu-conv-a')));
    await transition();
    await tester.tap(find.text('Đổi tiêu đề'));
    await transition();
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      'Tên mới',
    );
    await tester.pump();
    await tester.tap(find.text('Lưu'));
    await transition();
    expect(env.sessionsRepo.fetchRemoteSummariesCalls, before + 1);
    expect(find.text('Tên mới'), findsWidgets);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets(
    'Hội thoại đang chạy cho phép ghim, khóa xóa và đối soát danh sách',
    (tester) async {
      final env = await pumpDashboard(tester);
      final running = _summary('conv-run', 'Đang chạy', isRunning: true);
      env.sessionsRepo.emitSummaries([running]);
      await tester.pump();

      final menu = find.byKey(const Key('sidebar-session-menu-conv-run'));
      final pin = find.byKey(const Key('sidebar-pin-conversation'));
      final delete = find.byKey(const Key('sidebar-delete-conversation'));
      await tester.tap(menu);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(tester.widget<PopupMenuItem<String>>(pin).enabled, isTrue);
      expect(tester.widget<PopupMenuItem<String>>(delete).enabled, isFalse);

      final fetchesBeforePin = env.sessionsRepo.fetchRemoteSummariesCalls;
      final pendingPin = Completer<ServerActionResult>();
      env.sessionsRepo.pinResult = pendingPin.future;
      await tester.tap(pin);
      await tester.pump();
      expect(env.sessionsRepo.pinCalls, [
        (conversationId: 'conv-run', pinned: true),
      ]);
      expect(find.text('Đang ghim…'), findsOneWidget);
      expect(env.sessionsRepo.fetchRemoteSummariesCalls, fetchesBeforePin);

      env.sessionsRepo.remoteSummariesToReturn = [
        running.copyWith(pinned: true),
      ];
      pendingPin.complete(const ServerActionResult(ok: true));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(env.sessionsRepo.fetchRemoteSummariesCalls, fetchesBeforePin + 1);
      expect(find.text('Đang ghim…'), findsNothing);

      await tester.tap(menu);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(
        find.descendant(of: pin, matching: find.text('Bỏ ghim')),
        findsOneWidget,
      );
      expect(tester.widget<PopupMenuItem<String>>(pin).enabled, isTrue);
      expect(tester.widget<PopupMenuItem<String>>(delete).enabled, isFalse);
    },
  );

  testWidgets(
    'sidebar: Xem thêm mỗi lần 5, có nút thu gọn, menu ... thu gọn tất cả và giữ trạng thái khi project đổi chỗ',
    (tester) async {
      // Màn đủ cao để cả hai project và các nút Xem thêm nằm trong khung nhìn sidebar
      final env = await pumpDashboard(tester);
      tester.view.physicalSize = const Size(1400, 2600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pump();
      List<SessionSummary> build({bool bFirst = false}) {
        final a = [
          for (var i = 0; i < 12; i++)
            _summary(
              'a-$i',
              'Alpha $i',
              projectName: 'proj-a',
              projectPath: '/ws/proj-a',
              updatedAt: _t0.subtract(Duration(minutes: i + (bFirst ? 60 : 0))),
            ),
        ];
        final b = [
          for (var i = 0; i < 2; i++)
            _summary(
              'b-$i',
              'Beta $i',
              projectName: 'proj-b',
              projectPath: '/ws/proj-b',
              updatedAt: _t0.subtract(Duration(minutes: i + (bFirst ? 0 : 60))),
              isRunning: bFirst && i == 0,
            ),
        ];
        return [...a, ...b];
      }

      env.sessionsRepo.remoteSummariesToReturn = build();
      env.sessionsRepo.emitSummaries(build());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      final more = find.byKey(const Key('sidebar-show-more-proj-a'));
      final collapse = find.byKey(const Key('sidebar-collapse-list-proj-a'));
      expect(find.text('Alpha 4'), findsOneWidget);
      expect(find.text('Alpha 5'), findsNothing);
      expect(collapse, findsNothing);

      // Mỗi lần bấm hiện thêm 5 conversation
      await tester.tap(more);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('Alpha 9'), findsOneWidget);
      expect(find.text('Alpha 10'), findsNothing);
      expect(collapse, findsOneWidget);

      // Nút thu gọn đưa về 5
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(collapse);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('Alpha 5'), findsNothing);
      await tester.tap(more);
      await tester.pump(const Duration(milliseconds: 250));

      // Conversation đang chạy của proj-b đẩy proj-b lên đầu: proj-a vẫn giữ 10 dòng đang hiện
      env.sessionsRepo.remoteSummariesToReturn = build(bFirst: true);
      env.sessionsRepo.emitSummaries(build(bFirst: true));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('Alpha 9'), findsOneWidget);
      expect(find.text('Alpha 10'), findsNothing);

      // Menu ... của WORKSPACES: thu gọn tất cả project
      await tester.tap(find.byKey(const Key('sidebar-workspaces-menu')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const Key('sidebar-collapse-all')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Alpha 3'), findsNothing);
      expect(find.text('Beta 1'), findsNothing);
    },
  );

  testWidgets(
    'nút Clean trên sidebar kiểm tra, hỏi xác nhận, dọn vào Thùng rác và đối soát GET (không kẹt khi lỗi)',
    (tester) async {
      final env = await pumpDashboard(tester);
      final oldSummary = _summary(
        'conv-old',
        'Hội thoại cũ hơn 1 tháng',
        updatedAt: _t0.subtract(const Duration(days: 45)),
      );
      final pinnedSummary = _summary(
        'conv-pinned',
        'Hội thoại đã ghim',
        updatedAt: _t0.subtract(const Duration(days: 60)),
      );
      env.sessionsRepo.remoteSummariesToReturn = [pinnedSummary];
      env.sessionsRepo.emitSummaries([oldSummary, pinnedSummary]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      final menuBtn = find.byKey(const Key('sidebar-workspaces-menu'));
      final cleanItem = find.byKey(const Key('sidebar-clean-conversations'));
      Future<void> tapClean() async {
        await tester.tap(menuBtn);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(cleanItem);
      }

      expect(menuBtn, findsOneWidget);

      // 1. Khi không có conversation cũ cần dọn -> báo ngay, không mở hộp xác nhận
      final previewEmpty = Completer<CleanOldConversationsResult>();
      env.sessionsRepo.onCleanOldConversations = ({
        required olderThanDays,
        required dryRun,
      }) => previewEmpty.future;

      await tapClean();
      await tester.pump();
      // Phản hồi ngay trong khung hình đầu + chống bấm đúp
      expect(find.text('Đang kiểm tra…'), findsOneWidget);
      // Đang bận: menu được thay bằng nhãn trạng thái nên không bấm đúp được
      await tester.pump(const Duration(milliseconds: 200));
      expect(menuBtn, findsNothing);
      await tester.pump();
      expect(env.sessionsRepo.cleanCalls, hasLength(1));
      expect(env.sessionsRepo.cleanCalls.single.dryRun, isTrue);
      expect(env.sessionsRepo.cleanCalls.single.olderThanDays, 30);

      previewEmpty.complete(
        const CleanOldConversationsResult(
          ok: true,
          cleanedCount: 0,
          dryRun: true,
          message: 'Không có conversation nào quá 30 ngày không ghim cần dọn',
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(menuBtn, findsOneWidget);
      expect(find.byKey(const Key('clean-old-confirm')), findsNothing);

      // 2. Có 1 conversation cũ -> mở hộp xác nhận, bấm Hủy không gọi dọn thật
      env.sessionsRepo.cleanCalls.clear();
      env.sessionsRepo.onCleanOldConversations =
          ({
            required olderThanDays,
            required dryRun,
          }) async => CleanOldConversationsResult(
            ok: true,
            cleanedCount: 1,
            cleanedIds: const ['conv-old'],
            olderThanDays: olderThanDays,
            dryRun: dryRun,
            message: dryRun
                ? 'Tìm thấy 1 conversation quá 30 ngày không ghim có thể dọn'
                : 'Đã chuyển 1 conversation quá 30 ngày vào Thùng rác',
          );

      await tapClean();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('Dọn conversation cũ?'), findsOneWidget);
      expect(find.byKey(const Key('clean-old-confirm')), findsOneWidget);

      await tester.tap(find.byKey(const Key('clean-old-cancel')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(env.sessionsRepo.cleanCalls, hasLength(1));
      expect(menuBtn, findsOneWidget);

      // 3. Bấm xác nhận -> hiện "Đang dọn…", chờ máy chủ xác nhận rồi đối soát GET
      env.sessionsRepo.cleanCalls.clear();
      final execCompleter = Completer<CleanOldConversationsResult>();
      env.sessionsRepo.onCleanOldConversations =
          ({required olderThanDays, required dryRun}) {
            if (dryRun) {
              return Future.value(
                CleanOldConversationsResult(
                  ok: true,
                  cleanedCount: 1,
                  cleanedIds: const ['conv-old'],
                  olderThanDays: olderThanDays,
                  dryRun: true,
                ),
              );
            }
            return execCompleter.future;
          };

      await tapClean();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      final beforeSummariesCalls = env.sessionsRepo.fetchRemoteSummariesCalls;
      await tester.tap(find.byKey(const Key('clean-old-confirm')));
      await tester.pump();
      expect(find.text('Đang dọn…'), findsOneWidget);

      execCompleter.complete(
        const CleanOldConversationsResult(
          ok: true,
          cleanedCount: 1,
          cleanedIds: ['conv-old'],
          olderThanDays: 30,
          dryRun: false,
          message: 'Đã chuyển 1 conversation quá 30 ngày vào Thùng rác',
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(menuBtn, findsOneWidget);
      expect(env.sessionsRepo.cleanCalls.map((c) => c.dryRun).toList(), [
        true,
        false,
      ]);
      expect(
        env.sessionsRepo.fetchRemoteSummariesCalls,
        greaterThan(beforeSummariesCalls),
      );

      // 4. Lỗi máy chủ không làm kẹt trạng thái bận
      env.sessionsRepo.onCleanOldConversations =
          ({required olderThanDays, required dryRun}) async =>
              const CleanOldConversationsResult(
                ok: false,
                error: 'Không kết nối được máy chủ',
              );
      await tapClean();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(menuBtn, findsOneWidget);
    },
  );
}
