import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/network/server_action.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/core/storage/local_config_store.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/bridge/data/bridge_repository_impl.dart';
import 'package:muop_agent/features/bridge/domain/bridge_entities.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/chat_repository.dart';
import 'package:muop_agent/features/connection/domain/connection_repository.dart';
import 'package:muop_agent/features/dashboard/presentation/dashboard_screen.dart';
import 'package:muop_agent/features/fsmount/domain/fsmount_entities.dart';
import 'package:muop_agent/features/fsmount/domain/fsmount_repository.dart';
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
  final Set<String> subscribedEvents = {};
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
  Stream<dynamic> on(String event) {
    subscribedEvents.add(event);
    return _events
        .putIfAbsent(
          event,
          () => StreamController<dynamic>.broadcast(sync: true),
        )
        .stream;
  }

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
      return Future.value({'ok': false, 'error': 'No handler for $event'});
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

  Future<ConversationSyncPage?> Function({
    required String address,
    required String syncId,
    String? pageToken,
  })?
  onFetchSyncPage;

  void emitSummaries(List<SessionSummary> list) => _summaryListCtrl.add(list);
  void emitMeta(ServerMeta meta) => _metaCtrl.add(meta);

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
  void joinConversation(String conversationId) {}
  @override
  void leaveConversation(String conversationId) {}
  @override
  Future<List<ConversationSession>?> fetchRemoteSessions(
    String address,
  ) async => const [];
  @override
  Future<List<SessionSummary>?> fetchRemoteSessionSummaries(
    String address,
  ) async => const [];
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
  }) async => CleanOldConversationsResult(
    ok: true,
    olderThanDays: olderThanDays,
    dryRun: dryRun,
  );
  @override
  Future<ServerActionResult> setConversationPinned({
    required String address,
    required String conversationId,
    required bool pinned,
  }) async => const ServerActionResult(ok: true);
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
  }) async => null;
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
  void requestSync() {}

  Future<void> close() async {
    await _summaryListCtrl.close();
    await _summaryCtrl.close();
    await _metaCtrl.close();
    await _removedCtrl.close();
  }
}

class _FakeChatRepo implements ChatRepository {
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
  }) async => ChatSendResult(
    ok: true,
    status: ChatSendStatus.accepted,
    clientMessageId: clientMessageId ?? '',
    conversationId: conversationId ?? 'loc-1',
    rootId: conversationId ?? 'loc-1',
    projectPath: projectPath,
    source: 'claude-cli',
  );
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
  }) async => ChatSendResult(
    ok: false,
    status: ChatSendStatus.unknown,
    clientMessageId: clientMessageId,
    conversationId: '',
    projectPath: '',
  );
  @override
  Future<bool> stopRemoteChatTurn({
    required String address,
    required String conversationId,
  }) async => true;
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
  }) async => const ConversationRetryState(
    pending: null,
    decision: null,
    schedules: [],
  );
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

class _FakeFsmountRepo implements FsmountRepository {
  @override
  Stream<void> get changes => const Stream.empty();
  @override
  Future<MountListResult> listLocal(String address) async =>
      const MountListResult(ok: true, mounts: []);
  @override
  Future<MountListResult> listPeer(String address) async =>
      const MountListResult(ok: true, mounts: []);
  @override
  Future<MountActionResult> mountPeer(
    String address, {
    required String projectPath,
  }) async => const MountActionResult(ok: true);
  @override
  Future<MountActionResult> unmountPeer(
    String address, {
    required String projectPath,
  }) async => const MountActionResult(ok: true);
  @override
  Future<MountActionResult> unmountLocal(
    String address, {
    required String mountPoint,
  }) async => const MountActionResult(ok: true);
}

class _TestableBridgeRepo extends BridgeRepositoryImpl {
  _TestableBridgeRepo(super.socket, {this.onFetchPeerSession});

  BridgeStatus status = const BridgeStatus(
    url: 'http://192.168.1.20:8787',
    connected: true,
    error: '',
  );
  PeerMeta peerMeta = const PeerMeta(
    ok: true,
    hostname: 'Mac-Mini',
    models: ['claude-cli:claude-sonnet-5-5'],
    labels: {'claude-cli:claude-sonnet-5-5': 'Sonnet 5.5'},
    error: '',
  );
  List<Map<String, dynamic>> peerSessions = const [];
  int fetchPeerSessionCalls = 0;
  Future<Map<String, dynamic>?> Function(String id)? onFetchPeerSession;

  @override
  Future<BridgeStatus> fetchStatus(String address) async => status;

  @override
  Future<PeerMeta> fetchPeerMeta(String address) async => peerMeta;

  @override
  Future<List<Map<String, dynamic>>> fetchPeerSessions(String address) async =>
      peerSessions;

  @override
  Future<Map<String, dynamic>?> fetchPeerSession(
    String address, {
    required String id,
  }) async {
    fetchPeerSessionCalls++;
    final fn = onFetchPeerSession;
    if (fn != null) return fn(id);
    return null;
  }
}

final _t0 = DateTime.utc(2026, 12, 23, 10, 0, 0);

Map<String, dynamic> _stepJson(
  int index, {
  String? stepId,
  String type = 'PLANNER_RESPONSE',
  required String content,
  String clientMessageId = '',
}) {
  return AgentStep(
    stepIndex: index,
    stepId: stepId ?? 'peer-sid-$index',
    clientMessageId: clientMessageId,
    source: type == 'USER_INPUT' ? 'USER_EXPLICIT' : 'MODEL',
    type: type,
    status: 'DONE',
    createdAt: _t0.add(Duration(seconds: index + 1)),
    content: content,
    thinking: '',
    toolCalls: const [],
    inputTokens: 10,
    outputTokens: 20,
    cacheReadTokens: 0,
    agentName: type == 'USER_INPUT' ? 'user' : 'Coordinator',
    phase: AgentWorkflowPhase.completed,
    vietnameseTitle: type == 'USER_INPUT' ? 'Yêu cầu' : 'Phản hồi',
    vietnameseDetail: '',
  ).toJson();
}

Map<String, dynamic> _peerSessionDetailJson(
  String id, {
  String title = 'Phiên máy phụ',
  String projectName = 'proj-1',
  String projectPath = '/ws/proj-1',
  String selectedModel = 'claude-cli:claude-sonnet-5-5',
  List<Map<String, dynamic>> steps = const [],
}) {
  return {
    'id': id,
    'title': title,
    'status': 'completed',
    'createdAt': _t0.toIso8601String(),
    'updatedAt': _t0.add(const Duration(minutes: 1)).toIso8601String(),
    'projectName': projectName,
    'projectPath': projectPath,
    'source': 'claude-cli',
    'selectedModel': selectedModel,
    'steps': steps,
    'lanesLoaded': true,
  };
}

Map<String, dynamic> _streamJson(
  String cid, {
  required String text,
  bool isRunning = true,
  String projectPath = '/home/a/.local/share/muop-agent/mounts/abc123',
}) {
  return {
    'conversationId': cid,
    'projectPath': projectPath,
    'userPrompt': 'hello',
    'streamingText': text,
    'isRunning': isRunning,
    'activeStepType': isRunning ? 'responding' : 'done',
    'startedAt': _t0.toIso8601String(),
    'error': '',
  };
}

Future<void> _flushMicrotasks([int turns = 10]) async {
  for (var i = 0; i < turns; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  group('BridgeRepositoryImpl — kênh room bridge-peer và bỏ event legacy', () {
    test('watchEvents chỉ nghe bridge:status, bridge:session:summary, bridge:fsmount:update (không nghe bridge:chat:stream hay bridge:session:update)', () async {
      final transport = _FakeSocketTransport(connected: true);
      addTearDown(transport.close);
      final repo = BridgeRepositoryImpl(transport);

      final received = <BridgeEvent>[];
      final sub = repo.watchEvents().listen(received.add);
      addTearDown(sub.cancel);

      expect(
        transport.subscribedEvents,
        containsAll([
          'bridge:status',
          'bridge:session:summary',
          'bridge:fsmount:update',
        ]),
      );
      expect(transport.subscribedEvents, isNot(contains('bridge:chat:stream')));
      expect(
        transport.subscribedEvents,
        isNot(contains('bridge:session:update')),
      );

      transport.dispatch('bridge:session:summary', [
        {'id': 'peer-1', 'title': 'Tóm tắt máy phụ'},
      ]);
      transport.dispatch('bridge:chat:stream', {
        'conversationId': 'peer-1',
        'streamingText': 'legacy',
      });
      transport.dispatch('bridge:session:update', {
        'id': 'peer-1',
        'title': 'legacy',
      });
      await _flushMicrotasks();

      expect(received.map((e) => e.name).toList(), ['bridge:session:summary']);
    });

    test('watchPeerConversation / unwatchPeerConversation và 4 luồng bridge:conversation:* chuẩn hóa payload đúng', () async {
      final transport = _FakeSocketTransport(connected: true);
      addTearDown(transport.close);
      final repo = BridgeRepositoryImpl(transport);

      transport.onAck = (event, data) async {
        expect(event, 'bridge:watch');
        return {'ok': true, 'conversationId': 'peer-42'};
      };

      final updates = <Map<String, dynamic>>[];
      final streams = <Map<String, dynamic>>[];
      final resyncs = <BridgeConversationNotice>[];
      final gones = <BridgeConversationNotice>[];

      final s1 = repo.peerConversationUpdateStream.listen(updates.add);
      final s2 = repo.peerConversationStreamEvents.listen(streams.add);
      final s3 = repo.peerConversationResyncStream.listen(resyncs.add);
      final s4 = repo.peerConversationGoneStream.listen(gones.add);
      addTearDown(() async {
        await s1.cancel();
        await s2.cancel();
        await s3.cancel();
        await s4.cancel();
      });

      final ack = await repo.watchPeerConversation('peer-42', cursor: 'c5');
      expect(ack?.ok, isTrue);
      expect(ack?.conversationId, 'peer-42');
      expect(transport.ackCalls.single.event, 'bridge:watch');
      expect(transport.ackCalls.single.data, {
        'conversationId': 'peer-42',
        'cursor': 'c5',
      });

      // Kiểm tra payload bọc trong List một phần tử (Socket.IO Dart hay bọc)
      transport.dispatch('bridge:conversation:update', [
        {'rootId': 'peer-42', 'fromCursor': 'c5', 'toCursor': 'c6'},
      ]);
      transport.dispatch('bridge:conversation:stream', [
        {'rootId': 'peer-42', 'turnId': 't1', 'streamSeq': 1},
      ]);
      transport.dispatch('bridge:conversation:resync', [
        {'peerConversationId': 'peer-42'},
      ]);
      transport.dispatch('bridge:conversation:gone', [
        {'peerConversationId': 'peer-42'},
      ]);
      await _flushMicrotasks();

      expect(updates.single['toCursor'], 'c6');
      expect(streams.single['streamSeq'], 1);
      expect(resyncs.single.peerConversationId, 'peer-42');
      expect(gones.single.peerConversationId, 'peer-42');

      repo.unwatchPeerConversation();
      expect(transport.emitted.single.event, 'bridge:unwatch');
    });
  });

  group('BridgePeerWatchController — vòng đời watch, delta, stream, reconnect & gone', () {
    test('mở hội thoại máy phụ: emit bridge:watch (ack), tải chi tiết, nhận update/stream và chuẩn hóa metadata', () async {
      final transport = _FakeSocketTransport(connected: true);
      addTearDown(transport.close);
      final repo = BridgeRepositoryImpl(transport);

      final watchCompleter = Completer<Map<String, dynamic>>();
      transport.onAck = (event, data) {
        expect(event, 'bridge:watch');
        return watchCompleter.future;
      };

      var fetchCalls = 0;
      final controller = BridgePeerWatchController(
        gateway: transport,
        watchTransport: repo,
        serverAddress: 'http://127.0.0.1:8787',
        streamFlushInterval: Duration.zero,
        fetchPeerSession: ({required address, required id}) async {
          fetchCalls++;
          return _peerSessionDetailJson(
            id,
            title: '[Từ máy B] Phiên máy phụ',
            projectName: 'proj-1',
            projectPath: '/ws/proj-1',
            steps: [_stepJson(0, type: 'USER_INPUT', content: 'Hỏi ban đầu')],
          );
        },
      );
      addTearDown(controller.dispose);

      final openFuture = controller.openPeerConversation('peer-1');
      expect(controller.phase, ConversationSyncPhase.loading);
      expect(controller.canInteract, isFalse);
      expect(controller.blockedReason, 'Đang tải hội thoại…');

      watchCompleter.complete({'ok': true, 'conversationId': 'peer-1'});
      await openFuture;

      expect(fetchCalls, 1);
      expect(controller.phase, ConversationSyncPhase.synced);
      expect(controller.canInteract, isTrue);
      expect(controller.session?.title, 'Phiên máy phụ');
      expect(
        controller.session?.selectedModel,
        'peer:claude-cli:claude-sonnet-5-5',
      );
      expect(controller.session?.projectPath, '/ws/proj-1');
      expect(controller.steps.length, 1);

      // Nhận bridge:conversation:stream (với projectPath là /mounts/... phải được chuẩn hóa)
      transport.dispatch('bridge:conversation:stream', {
        'rootId': 'peer-1',
        'turnId': 'turn-1',
        'streamSeq': 1,
        'stream': _streamJson('peer-1', text: 'Đang trả lời...'),
      });
      await _flushMicrotasks();
      expect(controller.activeStream?.streamingText, 'Đang trả lời...');
      expect(controller.activeStream?.isRunning, isTrue);
      expect(controller.activeStream?.projectPath, '/ws/proj-1');

      // Gói streamSeq cũ hơn bị bỏ qua
      transport.dispatch('bridge:conversation:stream', {
        'rootId': 'peer-1',
        'turnId': 'turn-1',
        'streamSeq': 1,
        'stream': _streamJson('peer-1', text: 'Gói trùng cũ'),
      });
      await _flushMicrotasks();
      expect(controller.activeStream?.streamingText, 'Đang trả lời...');

      // Nhận bridge:conversation:update mang session có /mounts/ -> giữ projectPath đã ánh xạ
      transport.dispatch('bridge:conversation:update', {
        'rootId': 'peer-1',
        'fromCursor': 'c1',
        'toCursor': 'c2',
        'upserts': [_stepJson(1, content: 'Trả lời hoàn chỉnh')],
        'removedStepIds': <String>[],
        'session': {
          'id': 'peer-1',
          'title': 'Phiên máy phụ đã cập nhật',
          'status': 'completed',
          'createdAt': _t0.toIso8601String(),
          'updatedAt': _t0.add(const Duration(minutes: 2)).toIso8601String(),
          'projectName': '3b0cf23755d3e304',
          'projectPath':
              '/home/a/.local/share/muop-agent/mounts/3b0cf23755d3e304',
          'source': 'claude-cli',
          'selectedModel': 'claude-cli:claude-sonnet-5-5',
        },
        'stream': null,
      });
      await _flushMicrotasks();

      expect(controller.cursor, 'c2');
      expect(controller.steps.map((s) => s.content).toList(), [
        'Hỏi ban đầu',
        'Trả lời hoàn chỉnh',
      ]);
      expect(controller.session?.title, 'Phiên máy phụ đã cập nhật');
      expect(controller.session?.projectPath, '/ws/proj-1');
      expect(controller.session?.projectName, 'proj-1');
      expect(
        controller.session?.selectedModel,
        'peer:claude-cli:claude-sonnet-5-5',
      );
      expect(controller.activeStream, isNull);
    });

    test('ngắt kết nối -> emit bridge:unwatch; kết nối lại -> watch lại kèm cursor, bù delta KHÔNG tải lại toàn bộ', () async {
      final transport = _FakeSocketTransport(connected: true);
      addTearDown(transport.close);
      final repo = BridgeRepositoryImpl(transport);

      transport.onAck = (event, data) async {
        expect(event, 'bridge:watch');
        return {'ok': true, 'conversationId': 'peer-1'};
      };

      var fetchCalls = 0;
      final controller = BridgePeerWatchController(
        gateway: transport,
        watchTransport: repo,
        serverAddress: 'http://127.0.0.1:8787',
        streamFlushInterval: Duration.zero,
        fetchPeerSession: ({required address, required id}) async {
          fetchCalls++;
          return _peerSessionDetailJson(
            id,
            steps: [_stepJson(0, content: 'bước 0')],
          );
        },
      );
      addTearDown(controller.dispose);

      await controller.openPeerConversation('peer-1');
      expect(fetchCalls, 1);

      // Neo cursor c1 -> c2
      transport.dispatch('bridge:conversation:update', {
        'rootId': 'peer-1',
        'fromCursor': 'c1',
        'toCursor': 'c2',
        'upserts': [_stepJson(1, content: 'bước 1')],
      });
      await _flushMicrotasks();
      expect(controller.cursor, 'c2');

      // Cầu nối máy phụ ngắt kết nối (socket chính còn sống) -> phải emit bridge:unwatch và khóa UI
      controller.setPeerConnected(false);
      expect(
        transport.emitted.where((e) => e.event == 'bridge:unwatch').length,
        1,
      );
      expect(controller.phase, ConversationSyncPhase.disconnected);
      expect(controller.canInteract, isFalse);
      expect(controller.cursor, 'c2');
      expect(controller.steps.length, 2);

      // Cầu nối kết nối lại -> watch lại kèm cursor 'c2', KHÔNG gọi fetchPeerSession
      controller.setPeerConnected(true);
      await _flushMicrotasks();

      expect(
        fetchCalls,
        1,
        reason: 'Không được tải lại toàn bộ khi reconnect với cursor hợp lệ',
      );
      expect(controller.phase, ConversationSyncPhase.synced);
      expect(controller.canInteract, isTrue);
      expect(transport.ackCalls.length, 2);
      expect(transport.ackCalls.last.data, {
        'conversationId': 'peer-1',
        'cursor': 'c2',
      });

      // Bù delta nối tiếp c2 -> c3 sau khi reconnect
      transport.dispatch('bridge:conversation:update', {
        'rootId': 'peer-1',
        'fromCursor': 'c2',
        'toCursor': 'c3',
        'upserts': [_stepJson(2, content: 'bước 2 bù sau reconnect')],
      });
      await _flushMicrotasks();

      expect(controller.cursor, 'c3');
      expect(controller.steps.length, 3);
      expect(controller.steps.last.content, 'bước 2 bù sau reconnect');
      expect(fetchCalls, 1);

      // Mất socket chính -> kết nối lại + app resume cũng không tải lại toàn bộ
      transport.setConnected(false);
      expect(controller.phase, ConversationSyncPhase.disconnected);
      transport.setConnected(true);
      await _flushMicrotasks();
      expect(controller.phase, ConversationSyncPhase.synced);
      expect(transport.ackCalls.last.data, {
        'conversationId': 'peer-1',
        'cursor': 'c3',
      });
      expect(fetchCalls, 1);

      await controller.onAppResume();
      expect(controller.phase, ConversationSyncPhase.synced);
      expect(transport.ackCalls.last.data, {
        'conversationId': 'peer-1',
        'cursor': 'c3',
      });
      expect(fetchCalls, 1);
    });

    test('nhận bridge:conversation:resync hoặc phát hiện gap cursor -> đối soát lại qua fetchPeerSession', () async {
      final transport = _FakeSocketTransport(connected: true);
      addTearDown(transport.close);
      final repo = BridgeRepositoryImpl(transport);

      transport.onAck = (event, data) async => {
        'ok': true,
        'conversationId': 'peer-1',
      };

      var fetchCalls = 0;
      final controller = BridgePeerWatchController(
        gateway: transport,
        watchTransport: repo,
        serverAddress: 'http://127.0.0.1:8787',
        streamFlushInterval: Duration.zero,
        fetchPeerSession: ({required address, required id}) async {
          fetchCalls++;
          if (fetchCalls == 1) {
            return _peerSessionDetailJson(
              id,
              steps: [_stepJson(0, content: 'v0')],
            );
          }
          if (fetchCalls == 2) {
            return _peerSessionDetailJson(
              id,
              steps: [
                _stepJson(0, content: 'v0'),
                _stepJson(1, content: 'v1 sau resync'),
              ],
            );
          }
          return _peerSessionDetailJson(
            id,
            steps: [
              _stepJson(0, content: 'v0'),
              _stepJson(1, content: 'v1 sau resync'),
              _stepJson(2, content: 'v2 bù gap'),
              _stepJson(3, content: 'v3 bù gap'),
            ],
          );
        },
      );
      addTearDown(controller.dispose);

      await controller.openPeerConversation('peer-1');
      expect(fetchCalls, 1);

      // Nhận bridge:conversation:resync -> tải lại chi tiết
      transport.dispatch('bridge:conversation:resync', {
        'peerConversationId': 'peer-1',
      });
      await _flushMicrotasks();
      expect(fetchCalls, 2);
      expect(controller.phase, ConversationSyncPhase.synced);
      expect(controller.steps.last.content, 'v1 sau resync');

      // Neo cursor c10 rồi đẩy gói nhảy cóc c12 -> c13 (thiếu c10->c12)
      transport.dispatch('bridge:conversation:update', {
        'rootId': 'peer-1',
        'fromCursor': 'c9',
        'toCursor': 'c10',
        'upserts': [_stepJson(1, content: 'v1 c10')],
      });
      await _flushMicrotasks();
      expect(controller.cursor, 'c10');

      transport.dispatch('bridge:conversation:update', {
        'rootId': 'peer-1',
        'fromCursor': 'c12',
        'toCursor': 'c13',
        'upserts': [_stepJson(3, content: 'v3 nhảy cóc')],
      });
      await _flushMicrotasks();

      expect(fetchCalls, 3);
      expect(controller.phase, ConversationSyncPhase.synced);
      expect(controller.steps.length, 4);
      expect(controller.steps.last.content, 'v3 bù gap');
    });

    test('rời conversation, đổi server và nhận bridge:conversation:gone đều emit bridge:unwatch', () async {
      final transport = _FakeSocketTransport(connected: true);
      addTearDown(transport.close);
      final repo = BridgeRepositoryImpl(transport);

      transport.onAck = (event, data) async => {
        'ok': true,
        'conversationId': (data as Map)['conversationId'],
      };

      final controller = BridgePeerWatchController(
        gateway: transport,
        watchTransport: repo,
        serverAddress: 'http://127.0.0.1:8787',
        streamFlushInterval: Duration.zero,
        fetchPeerSession: ({required address, required id}) async =>
            _peerSessionDetailJson(id, steps: [_stepJson(0, content: 'ok')]),
      );
      addTearDown(controller.dispose);

      await controller.openPeerConversation('peer-A');
      controller.leavePeerConversation();
      expect(
        transport.emitted.where((e) => e.event == 'bridge:unwatch').length,
        1,
      );
      expect(controller.phase, ConversationSyncPhase.blank);

      // Đổi server -> emit bridge:unwatch
      await controller.openPeerConversation('peer-B');
      controller.updateServerAddress('http://192.168.1.99:8787');
      expect(
        transport.emitted.where((e) => e.event == 'bridge:unwatch').length,
        2,
      );
      expect(controller.phase, ConversationSyncPhase.blank);

      // Nhận bridge:conversation:gone -> đóng đăng ký, emit bridge:unwatch, không kẹt spinner
      await controller.openPeerConversation('peer-C');
      transport.dispatch('bridge:conversation:stream', {
        'rootId': 'peer-C',
        'turnId': 't1',
        'streamSeq': 1,
        'stream': _streamJson('peer-C', text: 'Đang chạy...'),
      });
      await _flushMicrotasks();
      expect(controller.activeStream, isNotNull);

      transport.dispatch('bridge:conversation:gone', {
        'peerConversationId': 'peer-C',
      });
      await _flushMicrotasks();

      expect(
        transport.emitted.where((e) => e.event == 'bridge:unwatch').length,
        3,
      );
      expect(controller.phase, ConversationSyncPhase.closed);
      expect(controller.isBusy, isFalse);
      expect(controller.canInteract, isFalse);
      expect(controller.activeStream, isNull);
      expect(controller.blockedReason, contains('không còn tồn tại'));
    });
  });

  group(
    'DashboardScreenView — tích hợp xem conversation máy phụ theo room',
    () {
      late Directory tempDir;

      setUp(() async {
        tempDir = await Directory.systemTemp.createTemp('bridge_peer_watch_');
        LocalConfigStore.testDirectoryOverride = tempDir;
      });

      tearDown(() async {
        LocalConfigStore.resetForTest();
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      testWidgets(
        'chọn conversation máy phụ từ bridge:session:summary -> bridge:watch, render chi tiết/stream, rời sang local -> bridge:unwatch',
        (tester) async {
          tester.view.physicalSize = const Size(1400, 960);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          final transport = _FakeSocketTransport(connected: true);
          final sessionsRepo = _FakeSessionRepo();
          final chatRepo = _FakeChatRepo();
          final interactionsRepo = _FakeInteractionsRepo();
          final bridgeRepo = _TestableBridgeRepo(
            transport,
            onFetchPeerSession: (id) async => _peerSessionDetailJson(
              id,
              title: 'Task máy phụ',
              steps: [
                _stepJson(0, type: 'USER_INPUT', content: 'Chạy trên máy phụ'),
              ],
            ),
          );
          final syncController = ConversationSyncController(
            gateway: transport,
            serverAddress: 'http://127.0.0.1:8787',
            sessionRepository: sessionsRepo,
            streamFlushInterval: Duration.zero,
          );
          final peerWatchController = BridgePeerWatchController(
            gateway: transport,
            watchTransport: bridgeRepo,
            serverAddress: 'http://127.0.0.1:8787',
            fetchPeerSession: ({required address, required id}) =>
                bridgeRepo.fetchPeerSession(address, id: id),
            streamFlushInterval: Duration.zero,
            initialPeerConnected: false,
          );

          transport.onAck = (event, data) async {
            final map = data as Map;
            if (event == 'bridge:watch') {
              return {'ok': true, 'conversationId': map['conversationId']};
            }
            if (event == 'conversation:watch') {
              return {
                'ok': true,
                'rootId': map['conversationId'],
                'viewId': map['viewId'],
                'mode': 'latest',
                'throughCursor': '1',
                'syncId': 'sync-local',
              };
            }
            if (event == 'conversation:head') {
              return {
                'ok': true,
                'rootId': map['rootId'],
                'throughCursor': '1',
              };
            }
            return {'ok': true};
          };

          sessionsRepo.onFetchSyncPage =
              ({required address, required syncId, pageToken}) async {
                return ConversationSyncPage(
                  ok: true,
                  rootId: 'local-1',
                  mode: 'latest',
                  throughCursor: '1',
                  upserts: [
                    AgentStep.fromJson(
                      _stepJson(0, type: 'USER_INPUT', content: 'Tin local'),
                    ),
                  ],
                  session: ConversationSession(
                    id: 'local-1',
                    title: 'Phiên máy chính',
                    createdAt: _t0,
                    updatedAt: _t0,
                    status: AgentStatus.completed,
                    currentPhase: AgentWorkflowPhase.completed,
                    projectName: 'proj-1',
                    projectPath: '/ws/proj-1',
                    source: 'claude-cli',
                    steps: const [],
                    subagentLanes: const [],
                    filesTouched: const [],
                    commandsRun: const [],
                    totalInputTokens: 0,
                    totalOutputTokens: 0,
                    totalCacheTokens: 0,
                  ),
                  hasStream: true,
                  stream: null,
                  hasMore: false,
                );
              };

          addTearDown(() async {
            peerWatchController.dispose();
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
                  bridgeRepository: bridgeRepo,
                  fsmountRepository: _FakeFsmountRepo(),
                  syncController: syncController,
                  peerWatchController: peerWatchController,
                  enableSetupCheck: false,
                  enableInitialQuotaFetch: false,
                  enableInitialPeerRefresh: false,
                ),
              ),
            ),
          );
          await tester.pump();

          // Nạp meta + 1 phiên local cho sidebar
          sessionsRepo.emitMeta(
            ServerMeta(
              hostname: 'Main-Host',
              lanIps: const ['127.0.0.1'],
              port: 8787,
              projects: [
                ProjectWorkspace(
                  id: 'proj-1',
                  name: 'proj-1',
                  path: '/ws/proj-1',
                  sessionCount: 1,
                  runningCount: 0,
                ),
              ],
              availableModels: const ['claude-cli:claude-sonnet-5-5'],
              modelLabels: const {'claude-cli:claude-sonnet-5-5': 'Sonnet 5.5'},
              modelContextLimits: const {},
              workspaceRoot: '/ws',
            ),
          );
          sessionsRepo.emitSummaries([
            SessionSummary(
              id: 'local-1',
              title: 'Phiên máy chính',
              createdAt: _t0,
              updatedAt: _t0,
              status: AgentStatus.completed,
              currentPhase: AgentWorkflowPhase.completed,
              projectName: 'proj-1',
              projectPath: '/ws/proj-1',
              source: 'claude-cli',
            ),
          ]);
          await tester.pumpAndSettle();

          // Máy phụ kết nối và đẩy tóm tắt qua `bridge:session:summary` (không dùng bridge:session:update)
          transport.dispatch('bridge:status', {
            'url': 'http://192.168.1.20:8787',
            'connected': true,
            'error': '',
          });
          transport.dispatch('bridge:session:summary', {
            'id': 'peer-99',
            'title': 'Task máy phụ',
            'status': 'completed',
            'createdAt': _t0.toIso8601String(),
            'updatedAt': _t0.add(const Duration(seconds: 30)).toIso8601String(),
            'projectName': 'proj-1',
            'projectPath': '/ws/proj-1',
            'source': 'claude-cli',
            'selectedModel': 'claude-cli:claude-sonnet-5-5',
          });
          await tester.pumpAndSettle();

          expect(find.text('Task máy phụ'), findsWidgets);

          // Bấm chọn conversation máy phụ -> emit bridge:watch {conversationId: 'peer-99'}
          await tester.tap(find.text('Task máy phụ').first);
          await tester.pumpAndSettle();

          final bridgeWatches = transport.ackCalls
              .where((c) => c.event == 'bridge:watch')
              .toList();
          expect(bridgeWatches.length, 1);
          expect(bridgeWatches.single.data, {'conversationId': 'peer-99'});
          expect(bridgeRepo.fetchPeerSessionCalls, 1);
          expect(find.text('Chạy trên máy phụ'), findsOneWidget);

          // Sự kiện legacy bridge:chat:stream không còn được nghe
          transport.dispatch('bridge:chat:stream', {
            'conversationId': 'peer-99',
            'streamingText': 'LEGACY_STREAM_IGNORED',
            'isRunning': true,
            'activeStepType': 'responding',
            'startedAt': _t0.toIso8601String(),
          });
          await tester.pump();
          expect(find.textContaining('LEGACY_STREAM_IGNORED'), findsNothing);

          // Nhận bridge:conversation:stream -> hiển thị nội dung stream (cả trong bubble lẫn thanh đang chạy)
          transport.dispatch('bridge:conversation:stream', {
            'rootId': 'peer-99',
            'turnId': 'turn-99',
            'streamSeq': 1,
            'stream': _streamJson('peer-99', text: 'STREAM_TU_ROOM_MAY_PHU'),
          });
          await tester.pump();
          expect(find.textContaining('STREAM_TU_ROOM_MAY_PHU'), findsWidgets);

          // Nhận bridge:conversation:update -> thêm bước mới và neo cursor c2
          transport.dispatch('bridge:conversation:update', {
            'rootId': 'peer-99',
            'fromCursor': 'c1',
            'toCursor': 'c2',
            'upserts': [_stepJson(1, content: 'DELTA_TU_ROOM_MAY_PHU')],
            'stream': null,
          });
          await tester.pump();
          expect(find.textContaining('DELTA_TU_ROOM_MAY_PHU'), findsWidgets);
          expect(peerWatchController.cursor, 'c2');

          // Cầu nối ngắt kết nối -> emit bridge:unwatch; kết nối lại -> watch lại kèm cursor, không gọi lại fetchPeerSession
          transport.dispatch('bridge:status', {
            'url': 'http://192.168.1.20:8787',
            'connected': false,
            'error': 'lost',
          });
          await tester.pump();
          expect(
            transport.emitted.where((e) => e.event == 'bridge:unwatch').length,
            1,
          );

          transport.dispatch('bridge:status', {
            'url': 'http://192.168.1.20:8787',
            'connected': true,
            'error': '',
          });
          await tester.pumpAndSettle();

          final rewatches = transport.ackCalls
              .where((c) => c.event == 'bridge:watch')
              .toList();
          expect(rewatches.length, 2);
          expect(rewatches.last.data, {
            'conversationId': 'peer-99',
            'cursor': 'c2',
          });
          expect(bridgeRepo.fetchPeerSessionCalls, 1);

          // Chuyển sang phiên máy chính -> emit bridge:unwatch
          await tester.tap(find.text('Phiên máy chính').first);
          await tester.pumpAndSettle();
          expect(
            transport.emitted.where((e) => e.event == 'bridge:unwatch').length,
            2,
          );
          expect(peerWatchController.phase, ConversationSyncPhase.blank);

          // Mở lại phiên máy phụ rồi nhận bridge:conversation:gone -> đóng đăng ký và khóa khung chat
          await tester.tap(find.text('Task máy phụ').first);
          await tester.pumpAndSettle();
          expect(peerWatchController.phase, ConversationSyncPhase.synced);

          transport.dispatch('bridge:conversation:gone', {
            'peerConversationId': 'peer-99',
          });
          await tester.pumpAndSettle();
          expect(peerWatchController.phase, ConversationSyncPhase.closed);
          expect(peerWatchController.canInteract, isFalse);
          expect(
            transport.emitted.where((e) => e.event == 'bridge:unwatch').length,
            3,
          );
          expect(
            find.textContaining('Hội thoại máy phụ không còn tồn tại'),
            findsOneWidget,
          );
        },
      );
    },
  );
}
