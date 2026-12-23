import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/sessions/data/conversation_sync_controller.dart';
import 'package:muop_agent/features/sessions/data/session_repository_impl.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

class _EmittedEvent {
  _EmittedEvent(this.event, this.data);
  final String event;
  final dynamic data;
}

class _FakeSocketTransport implements SocketTransport {
  _FakeSocketTransport({this._connected = true});

  bool _connected;
  final String _baseUrl = 'http://127.0.0.1:8787';
  final StreamController<bool> _statusController =
      StreamController<bool>.broadcast(sync: true);
  final StreamController<void> _connectController =
      StreamController<void>.broadcast(sync: true);
  final Map<String, StreamController<dynamic>> _events = {};

  final List<_EmittedEvent> emitted = [];
  final List<_EmittedEvent> ackCalls = [];

  Future<dynamic> Function(String event, dynamic data)? onEmitWithAck;

  @override
  String get connectedBaseUrl => _baseUrl;

  @override
  bool get connected => _connected;

  @override
  Stream<bool> get statusStream => _statusController.stream;

  @override
  Stream<void> get connectEvents => _connectController.stream;

  @override
  Stream<dynamic> on(String event) {
    return _events
        .putIfAbsent(
          event,
          () => StreamController<dynamic>.broadcast(sync: true),
        )
        .stream;
  }

  @override
  void emit(String event, [dynamic data]) {
    if (!_connected) return;
    emitted.add(_EmittedEvent(event, data));
  }

  @override
  Future<dynamic> emitWithAck(String event, dynamic data) {
    ackCalls.add(_EmittedEvent(event, data));
    if (!_connected) {
      return Future.error('Chưa kết nối tới server');
    }
    final handler = onEmitWithAck;
    if (handler == null) {
      return Future.value({'ok': false, 'error': 'No handler for $event'});
    }
    return handler(event, data);
  }

  void dispatch(String event, dynamic payload) {
    final ctrl = _events[event];
    if (ctrl != null && !ctrl.isClosed) {
      ctrl.add(payload);
    }
  }

  void setConnected(bool value, {bool emitConnectEvent = true}) {
    _connected = value;
    if (!_statusController.isClosed) _statusController.add(value);
    if (value && emitConnectEvent && !_connectController.isClosed) {
      _connectController.add(null);
    }
  }

  Future<void> close() async {
    await _statusController.close();
    await _connectController.close();
    for (final c in _events.values) {
      await c.close();
    }
    _events.clear();
  }
}

final _baseTime = DateTime.utc(2026, 12, 23, 10, 0, 0);

AgentStep _step(
  int index, {
  String? stepId,
  String content = '',
  String type = 'PLANNER_RESPONSE',
  String status = 'DONE',
  String clientMessageId = '',
  DateTime? createdAt,
}) {
  return AgentStep(
    stepIndex: index,
    source: type == 'USER_INPUT' ? 'USER_EXPLICIT' : 'MODEL',
    type: type,
    status: status,
    createdAt: createdAt ?? _baseTime.add(Duration(seconds: index)),
    content: content.isEmpty ? 'step-$index' : content,
    thinking: '',
    toolCalls: const [],
    inputTokens: 10,
    outputTokens: 20,
    cacheReadTokens: 0,
    agentName: 'Coordinator',
    phase: AgentWorkflowPhase.contractDiscovery,
    vietnameseTitle: 'Bước $index',
    vietnameseDetail: '',
    stepId: stepId ?? 'sid-$index',
    clientMessageId: clientMessageId,
  );
}

ConversationSession _sessionMeta(
  String id, {
  String title = 'Hội thoại A',
  AgentStatus status = AgentStatus.completed,
  bool lanesLoaded = true,
  List<SubagentLane> lanes = const [],
}) {
  return ConversationSession(
    id: id,
    title: title,
    createdAt: _baseTime,
    updatedAt: _baseTime.add(const Duration(minutes: 1)),
    status: status,
    currentPhase: AgentWorkflowPhase.contractDiscovery,
    steps: const [],
    subagentLanes: lanes,
    lanesLoaded: lanesLoaded,
    filesTouched: const [],
    commandsRun: const [],
    totalInputTokens: 100,
    totalOutputTokens: 200,
    totalCacheTokens: 0,
  );
}

ChatTurnStreamState _streamState(
  String conversationId, {
  required String text,
  bool isRunning = true,
  String error = '',
}) {
  return ChatTurnStreamState(
    conversationId: conversationId,
    projectPath: '/tmp/proj',
    userPrompt: 'hello',
    streamingText: text,
    isRunning: isRunning,
    activeStepType: isRunning ? 'responding' : 'done',
    startedAt: _baseTime,
    error: error,
  );
}

Future<void> _flushMicrotasks([int turns = 8]) async {
  for (var i = 0; i < turns; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  group('ConversationSyncController — mở hội thoại, phân trang bù, reconnect & head', () {
    test('mở hội thoại thành công: khóa khi loading, mở khóa sau khi đủ trang và chốt head', () async {
      final gateway = _FakeSocketTransport(connected: true);
      addTearDown(gateway.close);

      final watchCompleter = Completer<Map<String, dynamic>>();
      final syncCompleter = Completer<ConversationSyncPage>();
      final headCompleter = Completer<Map<String, dynamic>>();

      gateway.onEmitWithAck = (event, data) {
        if (event == 'conversation:watch') return watchCompleter.future;
        if (event == 'conversation:head') return headCompleter.future;
        throw StateError('Unexpected event $event');
      };

      final controller = ConversationSyncController(
        gateway: gateway,
        serverAddress: 'http://127.0.0.1:8787',
        fetchSyncPage: ({required address, required syncId, pageToken}) {
          expect(syncId, 'sync-1');
          expect(pageToken, isNull);
          return syncCompleter.future;
        },
        streamFlushInterval: Duration.zero,
      );
      addTearDown(controller.dispose);

      // Mở khi đang live -> ngay lập tức khóa ở trạng thái loading.
      final openFuture = controller.openConversation('conv-A');
      expect(controller.phase, ConversationSyncPhase.loading);
      expect(controller.canInteract, isFalse);
      expect(controller.isLocked, isTrue);
      expect(controller.isBusy, isTrue);
      expect(controller.blockedReason, 'Đang tải hội thoại…');

      final watchReq = gateway.ackCalls.single.data as Map;
      expect(watchReq['conversationId'], 'conv-A');
      expect(watchReq['viewId'], isNotEmpty);
      expect(watchReq.containsKey('cursor'), isFalse);

      watchCompleter.complete({
        'ok': true,
        'rootId': 'root-A',
        'viewId': watchReq['viewId'],
        'mode': 'latest',
        'throughCursor': '120',
        'syncId': 'sync-1',
      });
      await _flushMicrotasks();

      // Đã có ACK nhưng chưa xong GET -> vẫn khóa, cursor chưa tiến.
      expect(controller.canInteract, isFalse);
      expect(controller.cursor, isNull);

      syncCompleter.complete(
        ConversationSyncPage(
          ok: true,
          rootId: 'root-A',
          mode: 'latest',
          throughCursor: '120',
          upserts: [
            _step(
              118,
              content: 'câu hỏi',
              type: 'USER_INPUT',
              clientMessageId: 'cm-1',
            ),
            _step(119, content: 'trả lời'),
          ],
          session: _sessionMeta('root-A', title: 'Phiên gốc A'),
          stream: null,
          hasStream: true,
          hasMore: false,
        ),
      );
      await _flushMicrotasks();

      // Xong GET nhưng chưa chốt head -> vẫn khóa.
      expect(controller.canInteract, isFalse);
      expect(controller.cursor, '120');

      headCompleter.complete({
        'ok': true,
        'rootId': 'root-A',
        'throughCursor': '120',
      });
      await openFuture;

      expect(controller.phase, ConversationSyncPhase.synced);
      expect(controller.canInteract, isTrue);
      expect(controller.isBusy, isFalse);
      expect(controller.blockedReason, isNull);
      expect(controller.rootId, 'root-A');
      expect(controller.cursor, '120');
      expect(controller.session?.title, 'Phiên gốc A');
      expect(controller.steps.map((s) => s.stepId).toList(), [
        'sid-118',
        'sid-119',
      ]);
      expect(controller.steps.first.clientMessageId, 'cm-1');
    });

    test('ví dụ nghiệm thu: reconnect 120 → 245 (2 trang) + buffer 246–247 + sửa bước giữa + giữ trang cũ', () async {
      final gateway = _FakeSocketTransport(connected: true);
      addTearDown(gateway.close);

      var headCursor = '120';
      final watchCursors = <String?>[];
      final syncCalls = <String>[];

      gateway.onEmitWithAck = (event, data) async {
        final req = data as Map;
        if (event == 'conversation:watch') {
          final cur = req['cursor'] as String?;
          watchCursors.add(cur);
          if (cur == null) {
            return {
              'ok': true,
              'rootId': 'root-A',
              'viewId': req['viewId'],
              'mode': 'latest',
              'throughCursor': '120',
              'syncId': 'sync-initial',
            };
          }
          expect(cur, '120');
          return {
            'ok': true,
            'rootId': 'root-A',
            'viewId': req['viewId'],
            'mode': 'delta',
            'throughCursor': '245',
            'syncId': 'sync-delta',
          };
        }
        if (event == 'conversation:head') {
          return {'ok': true, 'rootId': 'root-A', 'throughCursor': headCursor};
        }
        throw StateError('Unexpected $event');
      };

      final page2Completer = Completer<ConversationSyncPage>();

      final controller = ConversationSyncController(
        gateway: gateway,
        serverAddress: 'http://127.0.0.1:8787',
        fetchSyncPage: ({required address, required syncId, pageToken}) async {
          syncCalls.add('$syncId:${pageToken ?? ''}');
          if (syncId == 'sync-initial') {
            return ConversationSyncPage(
              ok: true,
              rootId: 'root-A',
              mode: 'latest',
              throughCursor: '120',
              upserts: [
                _step(119, content: 'bước 119 ban đầu'),
                _step(120, content: 'bước 120'),
              ],
              session: _sessionMeta('root-A'),
              stream: null,
              hasStream: true,
              hasMore: false,
            );
          }
          if (syncId == 'sync-delta' && pageToken == null) {
            // Trong lúc tải trang 1, server phát sự kiện 246 và 247 (đến trước 245 xong).
            gateway.dispatch('conversation:update', {
              'rootId': 'root-A',
              'fromCursor': '245',
              'toCursor': '246',
              'upserts': [_step(246, content: 'live 246').toJson()],
              'removedStepIds': <String>[],
            });
            gateway.dispatch('conversation:update', {
              'rootId': 'root-A',
              'fromCursor': '246',
              'toCursor': '247',
              'upserts': [_step(247, content: 'live 247').toJson()],
              'removedStepIds': <String>[],
            });
            // Và thêm một gói trùng 245→246 phải bị loại.
            gateway.dispatch('conversation:update', {
              'rootId': 'root-A',
              'fromCursor': '245',
              'toCursor': '246',
              'upserts': [_step(246, content: 'live 246 dup').toJson()],
              'removedStepIds': <String>[],
            });
            return ConversationSyncPage(
              ok: true,
              rootId: 'root-A',
              mode: 'delta',
              throughCursor: '245',
              upserts: [
                // Sửa bước 119 ở giữa tại phiên bản 180
                _step(119, content: 'bước 119 đã sửa ở v180'),
                _step(180, content: 'bước 180'),
              ],
              hasMore: true,
              nextPageToken: 'p2',
            );
          }
          if (syncId == 'sync-delta' && pageToken == 'p2') {
            return page2Completer.future;
          }
          throw StateError('Unexpected sync call $syncId/$pageToken');
        },
        fetchOlderStepsPage:
            ({
              required address,
              required sessionId,
              beforeStepIndex,
              beforeAt,
              limit = 50,
            }) async {
              return SessionStepsPageResult(
                sessionId: sessionId,
                steps: [_step(100, content: 'lịch sử cũ 100')],
                hasMore: false,
                earliestStepIndex: 100,
                totalSteps: 3,
              );
            },
        streamFlushInterval: Duration.zero,
      );
      addTearDown(controller.dispose);

      await controller.openConversation('root-A');
      expect(controller.canInteract, isTrue);

      // Tải thêm lịch sử cũ 100 trước khi mất mạng.
      await controller.loadOlderSteps();
      expect(controller.steps.first.stepId, 'sid-100');

      // Mất mạng -> khóa ngay nhưng giữ toàn bộ nội dung và cursor 120.
      gateway.setConnected(false);
      expect(controller.phase, ConversationSyncPhase.disconnected);
      expect(controller.canInteract, isFalse);
      expect(controller.blockedReason, 'Mất kết nối');
      expect(controller.cursor, '120');
      expect(controller.steps.first.stepId, 'sid-100');

      // Kết nối lại -> bắt đầu đồng bộ bù delta từ cursor 120, khóa với nhãn đang đồng bộ.
      headCursor = '247';
      gateway.setConnected(true);
      await _flushMicrotasks();
      expect(controller.phase, ConversationSyncPhase.resyncing);
      expect(controller.canInteract, isFalse);
      expect(controller.blockedReason, 'Đang đồng bộ tin mới…');
      // Đang dừng giữa trang 1 và trang 2 -> cursor CHƯA được tiến!
      expect(controller.cursor, '120');

      page2Completer.complete(
        ConversationSyncPage(
          ok: true,
          rootId: 'root-A',
          mode: 'delta',
          throughCursor: '245',
          upserts: [_step(245, content: 'bước 245')],
          removedStepIds: const ['sid-120'],
          session: _sessionMeta('root-A', title: 'Phiên sau reconnect'),
          stream: null,
          hasStream: true,
          hasMore: false,
        ),
      );
      await _flushMicrotasks(16);

      expect(watchCursors, [null, '120']);
      expect(syncCalls, ['sync-initial:', 'sync-delta:', 'sync-delta:p2']);
      expect(controller.phase, ConversationSyncPhase.synced);
      expect(controller.canInteract, isTrue);
      expect(controller.cursor, '247');
      expect(controller.session?.title, 'Phiên sau reconnect');
      // Giữ lịch sử cũ 100, sửa 119 tại chỗ, xóa 120, nhận 180, 245, 246, 247 đúng một lần.
      expect(controller.steps.map((s) => s.stepId).toList(), [
        'sid-100',
        'sid-119',
        'sid-180',
        'sid-245',
        'sid-246',
        'sid-247',
      ]);
      expect(controller.steps[1].content, 'bước 119 đã sửa ở v180');
      expect(controller.steps[4].content, 'live 246');
    });
  });

  group('ConversationSyncController — thiếu/trùng event & head lệch', () {
    test('thiếu phiên bản (nhận 247 trước 246 khi đang ở 245) giữ khóa, không nhảy cursor và tự bù', () async {
      final gateway = _FakeSocketTransport(connected: true);
      addTearDown(gateway.close);

      var headCursor = '245';
      final recoveryCompleter = Completer<ConversationSyncPage>();
      var deltaWatchCount = 0;

      gateway.onEmitWithAck = (event, data) async {
        final req = data as Map;
        if (event == 'conversation:watch') {
          final cur = req['cursor'] as String?;
          if (cur == null) {
            return {
              'ok': true,
              'rootId': 'root-A',
              'viewId': req['viewId'],
              'mode': 'latest',
              'throughCursor': '245',
              'syncId': 's-init',
            };
          }
          deltaWatchCount++;
          expect(cur, '245');
          return {
            'ok': true,
            'rootId': 'root-A',
            'viewId': req['viewId'],
            'mode': 'delta',
            'throughCursor': '247',
            'syncId': 's-gap',
          };
        }
        if (event == 'conversation:head') {
          return {'ok': true, 'rootId': 'root-A', 'throughCursor': headCursor};
        }
        throw StateError('Unexpected $event');
      };

      final controller = ConversationSyncController(
        gateway: gateway,
        serverAddress: 'http://127.0.0.1:8787',
        fetchSyncPage: ({required address, required syncId, pageToken}) {
          if (syncId == 's-init') {
            return Future.value(
              ConversationSyncPage(
                ok: true,
                rootId: 'root-A',
                mode: 'latest',
                throughCursor: '245',
                upserts: [_step(245, content: 'v245')],
                session: _sessionMeta('root-A'),
                hasMore: false,
              ),
            );
          }
          return recoveryCompleter.future;
        },
        streamFlushInterval: Duration.zero,
      );
      addTearDown(controller.dispose);

      await controller.openConversation('root-A');
      expect(controller.canInteract, isTrue);
      expect(controller.cursor, '245');

      // Gói trùng 244→245 và gói cũ 240→241 phải bị bỏ qua, không kích hoạt bù.
      gateway.dispatch('conversation:update', {
        'rootId': 'root-A',
        'fromCursor': '244',
        'toCursor': '245',
        'upserts': [_step(245, content: 'dup').toJson()],
      });
      gateway.dispatch('conversation:update', {
        'rootId': 'root-A',
        'fromCursor': '240',
        'toCursor': '241',
        'upserts': [_step(241, content: 'stale').toJson()],
      });
      await _flushMicrotasks();
      expect(deltaWatchCount, 0);
      expect(controller.canInteract, isTrue);
      expect(controller.steps.single.content, 'v245');

      // Nhận 246→247 thiếu 245→246 -> khóa ngay, không áp dụng 247, cursor giữ 245!
      headCursor = '247';
      gateway.dispatch('conversation:update', {
        'rootId': 'root-A',
        'fromCursor': '246',
        'toCursor': '247',
        'upserts': [_step(247, content: 'premature 247').toJson()],
      });
      await _flushMicrotasks();

      expect(controller.phase, ConversationSyncPhase.resyncing);
      expect(controller.canInteract, isFalse);
      expect(controller.cursor, '245');
      expect(controller.steps.map((s) => s.stepId).toList(), ['sid-245']);
      expect(deltaWatchCount, 1);

      // Hoàn tất đồng bộ bù 246 và 247 -> mở khóa.
      recoveryCompleter.complete(
        ConversationSyncPage(
          ok: true,
          rootId: 'root-A',
          mode: 'delta',
          throughCursor: '247',
          upserts: [
            _step(246, content: 'bù 246'),
            _step(247, content: 'bù 247'),
          ],
          hasMore: false,
        ),
      );
      await _flushMicrotasks(16);

      expect(controller.phase, ConversationSyncPhase.synced);
      expect(controller.canInteract, isTrue);
      expect(controller.cursor, '247');
      expect(controller.steps.map((s) => s.content).toList(), [
        'v245',
        'bù 246',
        'bù 247',
      ]);
    });

    test('head báo phiên bản cao hơn sau khi xả bộ đệm -> tiếp tục bù trước khi mở khóa', () async {
      final gateway = _FakeSocketTransport(connected: true);
      addTearDown(gateway.close);

      var watchRound = 0;
      gateway.onEmitWithAck = (event, data) async {
        final req = data as Map;
        if (event == 'conversation:watch') {
          watchRound++;
          if (watchRound == 1) {
            return {
              'ok': true,
              'rootId': 'root-A',
              'viewId': req['viewId'],
              'mode': 'latest',
              'throughCursor': '10',
              'syncId': 's1',
            };
          }
          expect(req['cursor'], '10');
          return {
            'ok': true,
            'rootId': 'root-A',
            'viewId': req['viewId'],
            'mode': 'delta',
            'throughCursor': '12',
            'syncId': 's2',
          };
        }
        if (event == 'conversation:head') {
          return {'ok': true, 'rootId': 'root-A', 'throughCursor': '12'};
        }
        throw StateError('Unexpected $event');
      };

      final controller = ConversationSyncController(
        gateway: gateway,
        serverAddress: 'http://127.0.0.1:8787',
        fetchSyncPage: ({required address, required syncId, pageToken}) async {
          if (syncId == 's1') {
            return ConversationSyncPage(
              ok: true,
              rootId: 'root-A',
              mode: 'latest',
              throughCursor: '10',
              upserts: [_step(10)],
              hasMore: false,
            );
          }
          return ConversationSyncPage(
            ok: true,
            rootId: 'root-A',
            mode: 'delta',
            throughCursor: '12',
            upserts: [_step(11), _step(12)],
            hasMore: false,
          );
        },
        streamFlushInterval: Duration.zero,
      );
      addTearDown(controller.dispose);

      await controller.openConversation('root-A');
      expect(watchRound, 2);
      expect(controller.phase, ConversationSyncPhase.synced);
      expect(controller.cursor, '12');
      expect(controller.steps.map((s) => s.stepId).toList(), [
        'sid-10',
        'sid-11',
        'sid-12',
      ]);
    });
  });

  group('ConversationSyncController — lỗi, phân trang dở, hết hạn, resetRequired & đóng', () {
    test('lỗi ở trang 2 của phân trang bù không tiến cursor, tắt spinner và cho thử lại', () async {
      final gateway = _FakeSocketTransport(connected: true);
      addTearDown(gateway.close);

      var failSecondPage = true;
      var headCursor = '10';

      gateway.onEmitWithAck = (event, data) async {
        final req = data as Map;
        if (event == 'conversation:watch') {
          final cur = req['cursor'] as String?;
          if (cur == null) {
            return {
              'ok': true,
              'rootId': 'root-A',
              'viewId': req['viewId'],
              'mode': 'latest',
              'throughCursor': '10',
              'syncId': 'init',
            };
          }
          return {
            'ok': true,
            'rootId': 'root-A',
            'viewId': req['viewId'],
            'mode': 'delta',
            'throughCursor': '20',
            'syncId': 'delta-20',
          };
        }
        return {'ok': true, 'rootId': 'root-A', 'throughCursor': headCursor};
      };

      final controller = ConversationSyncController(
        gateway: gateway,
        serverAddress: 'http://127.0.0.1:8787',
        fetchSyncPage: ({required address, required syncId, pageToken}) async {
          if (syncId == 'init') {
            return ConversationSyncPage(
              ok: true,
              rootId: 'root-A',
              mode: 'latest',
              throughCursor: '10',
              upserts: [_step(10)],
              hasMore: false,
            );
          }
          if (pageToken == null) {
            return ConversationSyncPage(
              ok: true,
              rootId: 'root-A',
              mode: 'delta',
              throughCursor: '20',
              upserts: [_step(15)],
              hasMore: true,
              nextPageToken: 'p2',
            );
          }
          if (failSecondPage) {
            return const ConversationSyncPage(
              ok: false,
              error: 'Lỗi máy chủ khi tải trang 2',
              httpStatus: 500,
            );
          }
          return ConversationSyncPage(
            ok: true,
            rootId: 'root-A',
            mode: 'delta',
            throughCursor: '20',
            upserts: [_step(20)],
            hasMore: false,
          );
        },
        streamFlushInterval: Duration.zero,
      );
      addTearDown(controller.dispose);

      await controller.openConversation('root-A');
      expect(controller.cursor, '10');

      // Reconnect -> trang 2 lỗi.
      headCursor = '20';
      gateway.setConnected(false);
      gateway.setConnected(true);
      await _flushMicrotasks(16);

      expect(controller.phase, ConversationSyncPhase.error);
      expect(controller.isBusy, isFalse);
      expect(controller.canInteract, isFalse);
      expect(controller.canRetry, isTrue);
      expect(controller.blockedReason, 'Lỗi máy chủ khi tải trang 2');
      // Cursor và steps vẫn nguyên mốc 10 (không dính dữ liệu dở trang 1!).
      expect(controller.cursor, '10');
      expect(controller.steps.map((s) => s.stepId).toList(), ['sid-10']);

      // Bấm thử lại -> tải trọn vẹn từ cursor 10 và mở khóa.
      failSecondPage = false;
      await controller.retrySync();

      expect(controller.phase, ConversationSyncPhase.synced);
      expect(controller.canInteract, isTrue);
      expect(controller.cursor, '20');
      expect(controller.steps.map((s) => s.stepId).toList(), [
        'sid-10',
        'sid-15',
        'sid-20',
      ]);
    });

    test('syncId hết hạn (410) tự đồng bộ lại từ mốc đã áp dụng; resetRequired nạp lại trang cuối', () async {
      final gateway = _FakeSocketTransport(connected: true);
      addTearDown(gateway.close);

      var attempt = 0;
      gateway.onEmitWithAck = (event, data) async {
        final req = data as Map;
        if (event == 'conversation:watch') {
          attempt++;
          if (attempt == 1) {
            return {
              'ok': true,
              'rootId': 'root-A',
              'viewId': req['viewId'],
              'mode': 'latest',
              'throughCursor': 'g1:10',
              'syncId': 's-1',
            };
          }
          if (attempt == 2) {
            expect(req['cursor'], 'g1:10');
            return {
              'ok': true,
              'rootId': 'root-A',
              'viewId': req['viewId'],
              'mode': 'delta',
              'throughCursor': 'g1:12',
              'syncId': 's-expired',
            };
          }
          // Lần 3 sau 410 vẫn dùng cursor g1:10 và server trả resetRequired.
          expect(req['cursor'], 'g1:10');
          return {
            'ok': true,
            'rootId': 'root-A',
            'viewId': req['viewId'],
            'mode': 'latest',
            'throughCursor': 'g2:1',
            'syncId': 's-reset',
            'resetRequired': true,
            'reason': 'Nhật ký đã được dọn',
          };
        }
        return {
          'ok': true,
          'rootId': 'root-A',
          'throughCursor': attempt == 1 ? 'g1:10' : 'g2:1',
        };
      };

      final controller = ConversationSyncController(
        gateway: gateway,
        serverAddress: 'http://127.0.0.1:8787',
        fetchSyncPage: ({required address, required syncId, pageToken}) async {
          if (syncId == 's-1') {
            return ConversationSyncPage(
              ok: true,
              rootId: 'root-A',
              mode: 'latest',
              throughCursor: 'g1:10',
              upserts: [_step(10, content: 'cũ g1')],
              hasMore: false,
            );
          }
          if (syncId == 's-expired') {
            return const ConversationSyncPage(
              ok: false,
              error: 'Phiên đồng bộ đã hết hạn',
              errorCode: 'sync_expired',
              httpStatus: 410,
            );
          }
          return ConversationSyncPage(
            ok: true,
            rootId: 'root-A',
            mode: 'latest',
            throughCursor: 'g2:1',
            upserts: [_step(1, content: 'mới g2')],
            hasMore: false,
          );
        },
        streamFlushInterval: Duration.zero,
      );
      addTearDown(controller.dispose);

      await controller.openConversation('root-A');
      expect(controller.cursor, 'g1:10');

      await controller.onAppResume();
      expect(attempt, 3);
      expect(controller.phase, ConversationSyncPhase.synced);
      expect(controller.cursor, 'g2:1');
      expect(controller.state.resetReason, 'Nhật ký đã được dọn');
      expect(controller.steps.map((s) => s.content).toList(), ['mới g2']);
    });

    test(
      'hội thoại bị xóa hoặc mất quyền (404/deleted) đóng đăng ký và giữ khóa',
      () async {
        final gateway = _FakeSocketTransport(connected: true);
        addTearDown(gateway.close);

        gateway.onEmitWithAck = (event, data) async {
          return {
            'ok': false,
            'error': 'Hội thoại đã bị xóa',
            'errorCode': 'deleted',
          };
        };

        final controller = ConversationSyncController(
          gateway: gateway,
          serverAddress: 'http://127.0.0.1:8787',
          fetchSyncPage: ({
            required address,
            required syncId,
            pageToken,
          }) async => null,
        );
        addTearDown(controller.dispose);

        await controller.openConversation('deleted-conv');
        expect(controller.phase, ConversationSyncPhase.closed);
        expect(controller.canInteract, isFalse);
        expect(controller.isBusy, isFalse);
        expect(controller.canRetry, isFalse);
        expect(controller.blockedReason, 'Hội thoại đã bị xóa');
      },
    );

    test('lỗi tải lịch sử cũ chỉ kết thúc lượt tải đó, mở lại chat nếu phần mới nhất vẫn synced', () async {
      final gateway = _FakeSocketTransport(connected: true);
      addTearDown(gateway.close);

      final olderCompleter = Completer<SessionStepsPageResult?>();
      gateway.onEmitWithAck = (event, data) async {
        final req = data as Map;
        if (event == 'conversation:watch') {
          return {
            'ok': true,
            'rootId': 'root-A',
            'viewId': req['viewId'],
            'mode': 'latest',
            'throughCursor': '5',
            'syncId': 's1',
          };
        }
        return {'ok': true, 'rootId': 'root-A', 'throughCursor': '5'};
      };

      final controller = ConversationSyncController(
        gateway: gateway,
        serverAddress: 'http://127.0.0.1:8787',
        fetchSyncPage: ({required address, required syncId, pageToken}) async =>
            ConversationSyncPage(
              ok: true,
              rootId: 'root-A',
              mode: 'latest',
              throughCursor: '5',
              upserts: [_step(5)],
              hasMore: false,
            ),
        fetchOlderStepsPage: ({
          required address,
          required sessionId,
          beforeStepIndex,
          beforeAt,
          limit = 50,
        }) => olderCompleter.future,
      );
      addTearDown(controller.dispose);

      await controller.openConversation('root-A');
      expect(controller.canInteract, isTrue);

      final loadFuture = controller.loadOlderSteps();
      // Đang tải lịch sử cũ -> khóa thao tác!
      expect(controller.state.isLoadingOlderSteps, isTrue);
      expect(controller.canInteract, isFalse);
      expect(controller.isBusy, isTrue);

      olderCompleter.complete(null);
      await loadFuture;

      // Lỗi tải lịch sử cũ -> mở lại chat, báo olderStepsError.
      expect(controller.state.isLoadingOlderSteps, isFalse);
      expect(controller.state.olderStepsError, isNotNull);
      expect(controller.phase, ConversationSyncPhase.synced);
      expect(controller.canInteract, isTrue);
    });
  });

  group('ConversationSyncController — stale response A → B → A & rời room khi chat mới', () {
    test(
      'race A → B → A: phản hồi muộn của A-1 và B không thể ghi đè A-2',
      () async {
        final gateway = _FakeSocketTransport(connected: true);
        addTearDown(gateway.close);

        final ackByView = <String, Completer<Map<String, dynamic>>>{};
        final syncById = <String, Completer<ConversationSyncPage>>{};

        gateway.onEmitWithAck = (event, data) {
          final req = data as Map;
          if (event == 'conversation:watch') {
            final viewId = req['viewId'] as String;
            return ackByView.putIfAbsent(viewId, Completer.new).future;
          }
          if (event == 'conversation:head') {
            final rootId = req['rootId'] as String;
            return Future.value({
              'ok': true,
              'rootId': rootId,
              'throughCursor': rootId == 'A' ? 'a-2' : 'b-1',
            });
          }
          throw StateError('Unexpected $event');
        };

        final controller = ConversationSyncController(
          gateway: gateway,
          serverAddress: 'http://127.0.0.1:8787',
          fetchSyncPage: ({required address, required syncId, pageToken}) {
            return syncById.putIfAbsent(syncId, Completer.new).future;
          },
          streamFlushInterval: Duration.zero,
        );
        addTearDown(controller.dispose);

        // 1) Mở A (view-1)
        unawaited(controller.openConversation('A'));
        expect(controller.state.viewId, 'view-1');

        // 2) Đang chờ ACK A-1 -> bấm B (view-2)
        unawaited(controller.openConversation('B'));
        expect(controller.state.viewId, 'view-2');

        // Đã gửi unwatch cho view-1
        expect(
          gateway.emitted.any(
            (e) =>
                e.event == 'conversation:unwatch' &&
                (e.data as Map)['viewId'] == 'view-1' &&
                (e.data as Map)['conversationId'] == 'A',
          ),
          isTrue,
        );

        // B nhận ACK và bắt đầu GET sync-B
        ackByView['view-2']!.complete({
          'ok': true,
          'rootId': 'B',
          'viewId': 'view-2',
          'mode': 'latest',
          'throughCursor': 'b-1',
          'syncId': 'sync-B',
        });
        await _flushMicrotasks();

        // 3) Đang chờ GET của B -> quay lại A (view-3)
        final openA2 = controller.openConversation('A');
        expect(controller.state.viewId, 'view-3');

        // Đã gửi unwatch cho view-2
        expect(
          gateway.emitted.any(
            (e) =>
                e.event == 'conversation:unwatch' &&
                (e.data as Map)['viewId'] == 'view-2' &&
                (e.data as Map)['conversationId'] == 'B',
          ),
          isTrue,
        );

        // ACK muộn của A-1 (view-1) và GET muộn của B (sync-B) về bây giờ -> đều phải bị bỏ qua!
        ackByView['view-1']!.complete({
          'ok': true,
          'rootId': 'A',
          'viewId': 'view-1',
          'mode': 'latest',
          'throughCursor': 'a-stale',
          'syncId': 'sync-A-stale',
        });
        syncById['sync-B']!.complete(
          ConversationSyncPage(
            ok: true,
            rootId: 'B',
            mode: 'latest',
            throughCursor: 'b-1',
            upserts: [_step(99, content: 'dữ liệu B cũ')],
            session: _sessionMeta('B', title: 'B cũ'),
            hasMore: false,
          ),
        );
        await _flushMicrotasks();

        expect(controller.phase, ConversationSyncPhase.loading);
        expect(controller.steps, isEmpty);
        expect(controller.cursor, isNull);

        // Hoàn tất A-2 (view-3)
        ackByView['view-3']!.complete({
          'ok': true,
          'rootId': 'A',
          'viewId': 'view-3',
          'mode': 'latest',
          'throughCursor': 'a-2',
          'syncId': 'sync-A-2',
        });
        await _flushMicrotasks();
        syncById['sync-A-2']!.complete(
          ConversationSyncPage(
            ok: true,
            rootId: 'A',
            mode: 'latest',
            throughCursor: 'a-2',
            upserts: [_step(2, content: 'A chuẩn')],
            session: _sessionMeta('A', title: 'A chuẩn'),
            hasMore: false,
          ),
        );
        await openA2;

        // Event muộn của B không làm ảnh hưởng A-2.
        gateway.dispatch('conversation:update', {
          'rootId': 'B',
          'fromCursor': 'b-1',
          'toCursor': 'b-2',
          'upserts': [_step(100, content: 'B leak').toJson()],
        });
        await _flushMicrotasks();

        expect(controller.phase, ConversationSyncPhase.synced);
        expect(controller.rootId, 'A');
        expect(controller.cursor, 'a-2');
        expect(controller.steps.map((s) => s.content).toList(), ['A chuẩn']);
      },
    );

    test('rời room khi tạo chat mới: unwatch room cũ, bỏ qua mọi event và mở khóa theo socket live', () async {
      final gateway = _FakeSocketTransport(connected: true);
      addTearDown(gateway.close);

      gateway.onEmitWithAck = (event, data) async {
        final req = data as Map;
        if (event == 'conversation:watch') {
          return {
            'ok': true,
            'rootId': 'root-A',
            'viewId': req['viewId'],
            'mode': 'latest',
            'throughCursor': '5',
            'syncId': 's1',
          };
        }
        return {'ok': true, 'rootId': 'root-A', 'throughCursor': '5'};
      };

      final controller = ConversationSyncController(
        gateway: gateway,
        serverAddress: 'http://127.0.0.1:8787',
        fetchSyncPage: ({required address, required syncId, pageToken}) async =>
            ConversationSyncPage(
              ok: true,
              rootId: 'root-A',
              mode: 'latest',
              throughCursor: '5',
              upserts: [_step(5, content: 'bước A')],
              session: _sessionMeta('root-A'),
              hasMore: false,
            ),
        streamFlushInterval: Duration.zero,
      );
      addTearDown(controller.dispose);

      await controller.openConversation('root-A');
      final activeViewId = controller.state.viewId!;
      expect(controller.canInteract, isTrue);

      // Tạo chat mới -> rời room cũ ngay.
      controller.enterNewConversation();

      expect(controller.phase, ConversationSyncPhase.blank);
      expect(controller.rootId, isNull);
      expect(controller.cursor, isNull);
      expect(controller.steps, isEmpty);
      expect(controller.session, isNull);
      expect(controller.canInteract, isTrue);
      expect(
        gateway.emitted.any(
          (e) =>
              e.event == 'conversation:unwatch' &&
              (e.data as Map)['viewId'] == activeViewId &&
              (e.data as Map)['conversationId'] == 'root-A',
        ),
        isTrue,
      );

      // Event chi tiết đến khi đang ở chat mới phải bị bỏ qua hoàn toàn.
      gateway.dispatch('conversation:update', {
        'rootId': 'root-A',
        'fromCursor': '5',
        'toCursor': '6',
        'upserts': [_step(6, content: 'rò rỉ').toJson()],
      });
      gateway.dispatch('conversation:stream', {
        'rootId': 'root-A',
        'turnId': 't1',
        'streamSeq': 1,
        'stream': _streamState('root-A', text: 'stream rò rỉ').toJson(),
      });
      await _flushMicrotasks();
      expect(controller.steps, isEmpty);
      expect(controller.activeStream, isNull);

      // Mất mạng và nối lại ở chat mới: khóa theo socket, KHÔNG gửi conversation:watch!
      final ackCountBefore = gateway.ackCalls.length;
      gateway.setConnected(false);
      expect(controller.canInteract, isFalse);
      expect(controller.blockedReason, 'Mất kết nối');

      gateway.setConnected(true);
      await _flushMicrotasks();
      expect(controller.canInteract, isTrue);
      expect(gateway.ackCalls.length, ackCountBefore);
    });
  });

  group('ConversationSyncController — chat vừa tạo (pending) không bị đóng', () {
    ConversationSyncPage pageOf(String id) => ConversationSyncPage(
      ok: true,
      rootId: id,
      mode: 'latest',
      throughCursor: '1',
      upserts: [_step(1, content: 'lượt đầu')],
      session: _sessionMeta(id),
      hasMore: false,
    );

    test('watch trả pending hai lần (transcript chưa có) rồi ok: không đóng, thử lại và đồng bộ', () async {
      final gateway = _FakeSocketTransport(connected: true);
      addTearDown(gateway.close);
      var watchCalls = 0;
      gateway.onEmitWithAck = (event, data) async {
        final req = data as Map;
        if (event == 'conversation:watch') {
          watchCalls++;
          if (watchCalls <= 2) {
            return {
              'ok': false,
              'viewId': req['viewId'],
              'error': 'Hội thoại đang được tạo, thử lại sau ít giây.',
              'errorCode': 'pending',
            };
          }
          return {
            'ok': true,
            'rootId': 'root-N',
            'viewId': req['viewId'],
            'mode': 'latest',
            'throughCursor': '1',
            'syncId': 's1',
          };
        }
        return {'ok': true, 'rootId': 'root-N', 'throughCursor': '1'};
      };

      final controller = ConversationSyncController(
        gateway: gateway,
        serverAddress: 'http://127.0.0.1:8787',
        fetchSyncPage: ({required address, required syncId, pageToken}) async =>
            pageOf('root-N'),
        streamFlushInterval: Duration.zero,
        startingWatchRetryDelay: Duration.zero,
      );
      addTearDown(controller.dispose);

      await controller.openConversation('root-N');

      expect(watchCalls, 3);
      expect(controller.phase, ConversationSyncPhase.synced);
      expect(controller.canInteract, isTrue);
      expect(controller.steps.map((s) => s.content), ['lượt đầu']);
    });

    test('pending kéo dài hết số lần thử: báo lỗi có thể thử lại, KHÔNG đóng hội thoại', () async {
      final gateway = _FakeSocketTransport(connected: true);
      addTearDown(gateway.close);
      var watchCalls = 0;
      gateway.onEmitWithAck = (event, data) async {
        final req = data as Map;
        if (event == 'conversation:watch') {
          watchCalls++;
          return {
            'ok': false,
            'viewId': req['viewId'],
            'error': 'Hội thoại đang được tạo, thử lại sau ít giây.',
            'errorCode': 'pending',
          };
        }
        return {'ok': true, 'rootId': 'root-N', 'throughCursor': '1'};
      };

      final controller = ConversationSyncController(
        gateway: gateway,
        serverAddress: 'http://127.0.0.1:8787',
        fetchSyncPage: ({required address, required syncId, pageToken}) async =>
            pageOf('root-N'),
        streamFlushInterval: Duration.zero,
        startingWatchRetryDelay: Duration.zero,
        maxStartingWatchRetries: 3,
      );
      addTearDown(controller.dispose);

      await controller.openConversation('root-N');

      expect(watchCalls, 4);
      expect(controller.phase, ConversationSyncPhase.error);
      expect(controller.phase, isNot(ConversationSyncPhase.closed));
      expect(controller.canRetry, isTrue);
      expect(controller.blockedReason, contains('đang được tạo'));
    });

    test('not_found (đã xóa / không có lượt chạy) vẫn đóng ngay, không thử lại', () async {
      final gateway = _FakeSocketTransport(connected: true);
      addTearDown(gateway.close);
      var watchCalls = 0;
      gateway.onEmitWithAck = (event, data) async {
        final req = data as Map;
        if (event == 'conversation:watch') {
          watchCalls++;
          return {
            'ok': false,
            'viewId': req['viewId'],
            'error': 'Hội thoại không tồn tại hoặc đã bị ẩn.',
            'errorCode': 'not_found',
          };
        }
        return {'ok': true, 'rootId': 'root-N', 'throughCursor': '1'};
      };

      final controller = ConversationSyncController(
        gateway: gateway,
        serverAddress: 'http://127.0.0.1:8787',
        fetchSyncPage: ({required address, required syncId, pageToken}) async =>
            pageOf('root-N'),
        streamFlushInterval: Duration.zero,
        startingWatchRetryDelay: Duration.zero,
      );
      addTearDown(controller.dispose);

      await controller.openConversation('root-N');

      expect(watchCalls, 1);
      expect(controller.phase, ConversationSyncPhase.closed);
    });
  });

  group('ConversationSyncController — conversation:stream & SessionRepository sidebar summary', () {
    test('conversation:stream bỏ gói streamSeq cũ, gộp token và chặn gói muộn sau khi kết thúc lượt', () async {
      final gateway = _FakeSocketTransport(connected: true);
      addTearDown(gateway.close);

      gateway.onEmitWithAck = (event, data) async {
        final req = data as Map;
        if (event == 'conversation:watch') {
          return {
            'ok': true,
            'rootId': 'root-A',
            'viewId': req['viewId'],
            'mode': 'latest',
            'throughCursor': '1',
            'syncId': 's1',
          };
        }
        return {'ok': true, 'rootId': 'root-A', 'throughCursor': '1'};
      };

      final controller = ConversationSyncController(
        gateway: gateway,
        serverAddress: 'http://127.0.0.1:8787',
        fetchSyncPage: ({required address, required syncId, pageToken}) async =>
            ConversationSyncPage(
              ok: true,
              rootId: 'root-A',
              mode: 'latest',
              throughCursor: '1',
              upserts: [_step(1)],
              hasMore: false,
            ),
        streamFlushInterval: const Duration(milliseconds: 25),
      );
      addTearDown(controller.dispose);

      await controller.openConversation('root-A');

      var notifyCount = 0;
      controller.addListener(() => notifyCount++);

      // Gửi 3 chunk nhanh -> gộp lại, và gói seq=2 đến sau seq=3 bị bỏ qua.
      gateway.dispatch('conversation:stream', {
        'rootId': 'root-A',
        'turnId': 'turn-1',
        'streamSeq': 1,
        'stream': _streamState('root-A', text: 'Xin').toJson(),
      });
      gateway.dispatch('conversation:stream', {
        'rootId': 'root-A',
        'turnId': 'turn-1',
        'streamSeq': 3,
        'stream': _streamState('root-A', text: 'Xin chào bạn').toJson(),
      });
      gateway.dispatch('conversation:stream', {
        'rootId': 'root-A',
        'turnId': 'turn-1',
        'streamSeq': 2,
        'stream': _streamState('root-A', text: 'Xin chào (cũ)').toJson(),
      });

      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(notifyCount, 1);
      expect(controller.activeStream?.streamingText, 'Xin chào bạn');

      // Kết thúc lượt -> flush tức thì, gói muộn sau đó cho cùng turn-1 bị bỏ qua.
      gateway.dispatch('conversation:stream', {
        'rootId': 'root-A',
        'turnId': 'turn-1',
        'streamSeq': 4,
        'stream': _streamState(
          'root-A',
          text: 'Xong',
          isRunning: false,
        ).toJson(),
      });
      await _flushMicrotasks();
      expect(controller.activeStream?.isRunning, isFalse);

      gateway.dispatch('conversation:stream', {
        'rootId': 'root-A',
        'turnId': 'turn-1',
        'streamSeq': 5,
        'stream': _streamState(
          'root-A',
          text: 'hồi sinh lỗi',
          isRunning: true,
        ).toJson(),
      });
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(controller.activeStream?.isRunning, isFalse);
      expect(controller.activeStream?.streamingText, 'Xong');
    });

    test('SessionRepositoryImpl tách sidebar SessionSummary và không gọi request-streams', () async {
      final gateway = _FakeSocketTransport(connected: true);
      addTearDown(gateway.close);

      final repo = SessionRepositoryImpl(gateway);
      final summaryLists = <List<SessionSummary>>[];
      final singleSummaries = <SessionSummary>[];
      final sub1 = repo.sessionsSummaryListStream.listen(summaryLists.add);
      final sub2 = repo.sessionSummaryStream.listen(singleSummaries.add);
      addTearDown(() async {
        await sub1.cancel();
        await sub2.cancel();
      });

      repo.requestSync();
      expect(gateway.emitted.map((e) => e.event).toList(), [
        'request-sessions',
        'request-meta',
      ]);

      gateway.dispatch('sessions:list', {
        'sessions': [
          {
            'id': 'c1',
            'title': 'Phiên 1',
            'createdAt': _baseTime.toIso8601String(),
            'updatedAt': _baseTime.toIso8601String(),
            'status': 'completed',
            'currentPhase': 'completed',
            'projectName': 'muop-agent',
            'projectPath': '/tmp/muop-agent',
            'source': 'claude-cli',
            'isRunning': false,
            'filesCount': 3,
          },
        ],
      });
      gateway.dispatch('session:summary', {
        'id': 'c2',
        'title': 'Phiên 2 đang chạy',
        'createdAt': _baseTime.toIso8601String(),
        'updatedAt': _baseTime
            .add(const Duration(minutes: 5))
            .toIso8601String(),
        'status': 'running',
        'currentPhase': 'parallelExecution',
        'projectName': 'muop-agent',
        'projectPath': '/tmp/muop-agent',
        'source': 'agy',
        'isRunning': true,
        'filesCount': 1,
      });
      await _flushMicrotasks();

      expect(summaryLists, hasLength(1));
      expect(summaryLists.single.single.id, 'c1');
      expect(summaryLists.single.single.filesCount, 3);

      expect(singleSummaries, hasLength(1));
      expect(singleSummaries.single.id, 'c2');
      expect(singleSummaries.single.isRunning, isTrue);

      final mergedSidebar = upsertSessionSummary(
        summaryLists.single,
        singleSummaries.single,
      );
      expect(mergedSidebar.map((s) => s.id).toList(), ['c2', 'c1']);
    });

    test('buffer nhận ngược thứ tự (246→247 trước 245→246) được xả nối tiếp đúng một lần không cần gọi lại', () async {
      final gateway = _FakeSocketTransport(connected: true);
      addTearDown(gateway.close);

      var watchCount = 0;
      gateway.onEmitWithAck = (event, data) async {
        final req = data as Map;
        if (event == 'conversation:watch') {
          watchCount++;
          return {
            'ok': true,
            'rootId': 'root-A',
            'viewId': req['viewId'],
            'mode': 'latest',
            'throughCursor': '245',
            'syncId': 's1',
          };
        }
        return {'ok': true, 'rootId': 'root-A', 'throughCursor': '247'};
      };

      final controller = ConversationSyncController(
        gateway: gateway,
        serverAddress: 'http://127.0.0.1:8787',
        fetchSyncPage: ({required address, required syncId, pageToken}) async {
          // 246→247 đến TRƯỚC 245→246 trong lúc tải GET.
          gateway.dispatch('conversation:update', {
            'rootId': 'root-A',
            'fromCursor': '246',
            'toCursor': '247',
            'upserts': [_step(247, content: 'v247').toJson()],
          });
          gateway.dispatch('conversation:update', {
            'rootId': 'root-A',
            'fromCursor': '245',
            'toCursor': '246',
            'upserts': [_step(246, content: 'v246').toJson()],
          });
          return ConversationSyncPage(
            ok: true,
            rootId: 'root-A',
            mode: 'latest',
            throughCursor: '245',
            upserts: [_step(245, content: 'v245')],
            hasMore: false,
          );
        },
        streamFlushInterval: Duration.zero,
      );
      addTearDown(controller.dispose);

      await controller.openConversation('root-A');
      expect(watchCount, 1);
      expect(controller.phase, ConversationSyncPhase.synced);
      expect(controller.cursor, '247');
      expect(controller.steps.map((s) => s.content).toList(), [
        'v245',
        'v246',
        'v247',
      ]);
    });

    test(
      'tràn bộ đệm trong lúc đồng bộ -> tự đồng bộ bù lại trước khi mở khóa',
      () async {
        final gateway = _FakeSocketTransport(connected: true);
        addTearDown(gateway.close);

        var watchCount = 0;
        gateway.onEmitWithAck = (event, data) async {
          final req = data as Map;
          if (event == 'conversation:watch') {
            watchCount++;
            if (watchCount == 1) {
              return {
                'ok': true,
                'rootId': 'root-A',
                'viewId': req['viewId'],
                'mode': 'latest',
                'throughCursor': '10',
                'syncId': 's1',
              };
            }
            expect(req['cursor'], '10');
            return {
              'ok': true,
              'rootId': 'root-A',
              'viewId': req['viewId'],
              'mode': 'delta',
              'throughCursor': '13',
              'syncId': 's2',
            };
          }
          return {'ok': true, 'rootId': 'root-A', 'throughCursor': '13'};
        };

        final controller = ConversationSyncController(
          gateway: gateway,
          serverAddress: 'http://127.0.0.1:8787',
          maxBufferedUpdates: 2,
          fetchSyncPage:
              ({required address, required syncId, pageToken}) async {
                if (syncId == 's1') {
                  for (var i = 11; i <= 13; i++) {
                    gateway.dispatch('conversation:update', {
                      'rootId': 'root-A',
                      'fromCursor': '${i - 1}',
                      'toCursor': '$i',
                      'upserts': [_step(i).toJson()],
                    });
                  }
                  return ConversationSyncPage(
                    ok: true,
                    rootId: 'root-A',
                    mode: 'latest',
                    throughCursor: '10',
                    upserts: [_step(10)],
                    hasMore: false,
                  );
                }
                return ConversationSyncPage(
                  ok: true,
                  rootId: 'root-A',
                  mode: 'delta',
                  throughCursor: '13',
                  upserts: [_step(11), _step(12), _step(13)],
                  hasMore: false,
                );
              },
          streamFlushInterval: Duration.zero,
        );
        addTearDown(controller.dispose);

        await controller.openConversation('root-A');
        expect(watchCount, 2);
        expect(controller.phase, ConversationSyncPhase.synced);
        expect(controller.cursor, '13');
        expect(controller.steps.map((s) => s.stepId).toList(), [
          'sid-10',
          'sid-11',
          'sid-12',
          'sid-13',
        ]);
      },
    );

    test(
      'quá giờ watch ACK tắt spinner, không kẹt và cho phép thử lại',
      () async {
        final gateway = _FakeSocketTransport(connected: true);
        addTearDown(gateway.close);

        final neverCompletes = Completer<dynamic>();
        gateway.onEmitWithAck = (event, data) => neverCompletes.future;

        final controller = ConversationSyncController(
          gateway: gateway,
          serverAddress: 'http://127.0.0.1:8787',
          ackTimeout: const Duration(milliseconds: 30),
          fetchSyncPage: ({
            required address,
            required syncId,
            pageToken,
          }) async => null,
        );
        addTearDown(controller.dispose);

        await controller.openConversation('root-A');
        expect(controller.phase, ConversationSyncPhase.error);
        expect(controller.isBusy, isFalse);
        expect(controller.canInteract, isFalse);
        expect(controller.canRetry, isTrue);
        expect(controller.blockedReason, contains('hết thời gian chờ'));
      },
    );

    test('tải trang lịch sử cũ đồng thời nhận xóa/sửa bước: không ghi đè bản mới hay khôi phục bước đã xóa', () async {
      final gateway = _FakeSocketTransport(connected: true);
      addTearDown(gateway.close);

      final olderCompleter = Completer<SessionStepsPageResult>();
      gateway.onEmitWithAck = (event, data) async {
        final req = data as Map;
        if (event == 'conversation:watch') {
          return {
            'ok': true,
            'rootId': 'root-A',
            'viewId': req['viewId'],
            'mode': 'latest',
            'throughCursor': '10',
            'syncId': 's1',
          };
        }
        return {'ok': true, 'rootId': 'root-A', 'throughCursor': '10'};
      };

      final controller = ConversationSyncController(
        gateway: gateway,
        serverAddress: 'http://127.0.0.1:8787',
        fetchSyncPage: ({required address, required syncId, pageToken}) async =>
            ConversationSyncPage(
              ok: true,
              rootId: 'root-A',
              mode: 'latest',
              throughCursor: '10',
              upserts: [
                _step(50, content: 'bản gốc 50'),
                _step(51),
              ],
              hasMore: false,
            ),
        fetchOlderStepsPage: ({
          required address,
          required sessionId,
          beforeStepIndex,
          beforeAt,
          limit = 50,
        }) => olderCompleter.future,
      );
      addTearDown(controller.dispose);

      await controller.openConversation('root-A');
      final loadFuture = controller.loadOlderSteps();

      // Trong lúc trang cũ đang bay, server đẩy update sửa bước 50 và xóa bước 48.
      gateway.dispatch('conversation:update', {
        'rootId': 'root-A',
        'fromCursor': '10',
        'toCursor': '11',
        'upserts': [_step(50, content: 'bản MỚI 50').toJson()],
        'removedStepIds': ['sid-48'],
      });
      await _flushMicrotasks();

      // Trang cũ về muộn mang bản cũ của 50 và bước 48 đã bị xóa.
      olderCompleter.complete(
        SessionStepsPageResult(
          sessionId: 'root-A',
          steps: [
            _step(47, content: 'cũ 47'),
            _step(48, content: '48 đã xóa'),
            _step(50, content: 'bản CŨ 50'),
          ],
          hasMore: false,
          earliestStepIndex: 47,
          totalSteps: 4,
        ),
      );
      await loadFuture;

      expect(controller.steps.map((s) => s.stepId).toList(), [
        'sid-47',
        'sid-50',
        'sid-51',
      ]);
      expect(controller.steps[1].content, 'bản MỚI 50');
      expect(controller.canInteract, isTrue);
    });

    test('reconcile phát hiện head tiến trước -> tự khóa và đồng bộ bù; handleSessionRemoved đóng room', () async {
      final gateway = _FakeSocketTransport(connected: true);
      addTearDown(gateway.close);

      var headCursor = '10';
      gateway.onEmitWithAck = (event, data) async {
        final req = data as Map;
        if (event == 'conversation:watch') {
          final cur = req['cursor'] as String?;
          return {
            'ok': true,
            'rootId': 'root-A',
            'viewId': req['viewId'],
            'mode': cur == null ? 'latest' : 'delta',
            'throughCursor': headCursor,
            'syncId': cur == null ? 's1' : 's2',
          };
        }
        return {'ok': true, 'rootId': 'root-A', 'throughCursor': headCursor};
      };

      final controller = ConversationSyncController(
        gateway: gateway,
        serverAddress: 'http://127.0.0.1:8787',
        fetchSyncPage: ({required address, required syncId, pageToken}) async {
          if (syncId == 's1') {
            return ConversationSyncPage(
              ok: true,
              rootId: 'root-A',
              mode: 'latest',
              throughCursor: '10',
              upserts: [_step(10)],
              hasMore: false,
            );
          }
          return ConversationSyncPage(
            ok: true,
            rootId: 'root-A',
            mode: 'delta',
            throughCursor: '11',
            upserts: [_step(11, content: 'sau đối soát')],
            hasMore: false,
          );
        },
        streamFlushInterval: Duration.zero,
      );
      addTearDown(controller.dispose);

      await controller.openConversation('root-A');
      expect(controller.cursor, '10');

      headCursor = '11';
      await controller.reconcile();
      expect(controller.cursor, '11');
      expect(controller.steps.last.content, 'sau đối soát');
      expect(controller.canInteract, isTrue);

      controller.handleSessionRemoved('root-A');
      expect(controller.phase, ConversationSyncPhase.closed);
      expect(controller.canInteract, isFalse);
      expect(controller.blockedReason, 'Hội thoại đã bị xóa');
    });
  });
}
