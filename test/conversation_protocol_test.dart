// Kiểm thử hợp đồng giao thức ChatView (docs/CHAT_VIEW_SYNC_PLAN.md mục 4, 5, 7) giữa Rust và Flutter.
//
// Các payload trong `_fixtureJson` được CHỤP NGUYÊN VĂN từ server cô lập thật (MUOP_ISOLATED=1, CLI claude giả,
// xem server/scripts/test_conversation_sync.py và AGENTS.md mục 8.23), chỉ thay đường dẫn thư mục tạm. Mục tiêu:
// bắt lệch tên trường hay kiểu dữ liệu giữa hai phía mà test dùng dữ liệu tự dựng không thấy được.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/sessions/data/conversation_sync_controller.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

const _fixtureJson = r'''
{
 "head": {
  "ok": true,
  "rootId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
  "throughCursor": "8d3ffaed-9ba8-455a-ab1f-6aa9a6ffdc2a:2"
 },
 "sendAccepted": {
  "clientMessageId": "fx-1",
  "conversationId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
  "delivery": "",
  "error": "",
  "errorCode": "",
  "ok": true,
  "projectPath": "/tmp/fixture/project",
  "retryable": false,
  "rootId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
  "source": "claude-cli",
  "status": "accepted"
 },
 "sendConflict": {
  "clientMessageId": "fx-1",
  "conversationId": "",
  "delivery": "",
  "error": "Mã tin nhắn này đã được dùng cho một nội dung khác. Hãy gửi tin mới với mã mới.",
  "errorCode": "clientMessageConflict",
  "ok": false,
  "projectPath": "/tmp/fixture/project",
  "retryable": false,
  "rootId": "",
  "source": "",
  "status": "failed"
 },
 "sendFailed": {
  "clientMessageId": "fx-3",
  "conversationId": "",
  "delivery": "",
  "error": "Chưa chọn project hợp lệ cho lượt chat",
  "errorCode": "",
  "ok": false,
  "projectPath": "/nonexistent",
  "retryable": true,
  "rootId": "",
  "source": "",
  "status": "failed"
 },
 "statusFound": {
  "clientMessageId": "fx-1",
  "conversationId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
  "createdAt": "2026-12-23T11:40:42.487606807+00:00",
  "delivery": "",
  "error": "",
  "errorCode": "",
  "found": true,
  "ok": true,
  "projectPath": "/tmp/fixture/project",
  "retryable": false,
  "rootId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
  "source": "claude-cli",
  "status": "accepted",
  "updatedAt": "2026-12-23T11:40:42.689521242+00:00"
 },
 "statusUnknown": {
  "clientMessageId": "nope",
  "error": "",
  "errorCode": "",
  "found": false,
  "ok": true,
  "retryable": false,
  "status": "unknown"
 },
 "streams": [
  {
   "rootId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
   "stream": {
    "activeStepType": "agent_response",
    "awaitingAnswer": false,
    "backgroundTasks": [],
    "conversationId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
    "error": "",
    "isRunning": true,
    "model": "claude-cli:fake-pm",
    "permissionRequest": null,
    "projectPath": "/tmp/fixture/project",
    "provider": "claude-cli",
    "startedAt": "2026-12-23T11:40:42.600278593+00:00",
    "streamingText": "đang giữ lượt",
    "thinkingText": "",
    "thinkingTokens": 0,
    "userPrompt": "[[FAKE sleep=1]] [[FAKE ok]] xin chào",
    "verificationUrl": ""
   },
   "streamSeq": 2,
   "turnId": "2026-12-23T11:40:42.600278593+00:00"
  },
  {
   "rootId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
   "stream": {
    "activeStepType": "agent_response",
    "awaitingAnswer": false,
    "backgroundTasks": [],
    "conversationId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
    "error": "",
    "isRunning": true,
    "model": "claude-cli:fake-pm",
    "permissionRequest": null,
    "projectPath": "/tmp/fixture/project",
    "provider": "claude-cli",
    "startedAt": "2026-12-23T11:40:42.600278593+00:00",
    "streamingText": "FAKE-REPLY ok\n<muop-report>{\"status\": \"done\", \"summary\": \"fake ok\", \"filesChanged\": [], \"checks\": [\"fake\"], \"issues\": []}</muop-report>",
    "thinkingText": "",
    "thinkingTokens": 0,
    "userPrompt": "[[FAKE sleep=1]] [[FAKE ok]] xin chào",
    "verificationUrl": ""
   },
   "streamSeq": 3,
   "turnId": "2026-12-23T11:40:42.600278593+00:00"
  },
  {
   "rootId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
   "stream": {
    "activeStepType": "done",
    "awaitingAnswer": false,
    "backgroundTasks": [],
    "conversationId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
    "error": "",
    "isRunning": false,
    "model": "claude-cli:fake-pm",
    "permissionRequest": null,
    "projectPath": "/tmp/fixture/project",
    "provider": "claude-cli",
    "startedAt": "2026-12-23T11:40:42.600278593+00:00",
    "streamingText": "FAKE-REPLY ok\n<muop-report>{\"status\": \"done\", \"summary\": \"fake ok\", \"filesChanged\": [], \"checks\": [\"fake\"], \"issues\": []}</muop-report>",
    "thinkingText": "",
    "thinkingTokens": 0,
    "userPrompt": "[[FAKE sleep=1]] [[FAKE ok]] xin chào",
    "verificationUrl": ""
   },
   "streamSeq": 4,
   "turnId": "2026-12-23T11:40:42.600278593+00:00"
  }
 ],
 "syncDeltaPage": {
  "hasMore": false,
  "mode": "delta",
  "ok": true,
  "removedStepIds": [],
  "rootId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
  "session": {
   "availableAgents": [],
   "commandsRun": [],
   "contextModel": "claude-cli:fake-pm",
   "contextTokens": 10,
   "createdAt": "2026-12-23T11:40:42.688Z",
   "currentPhase": "completed",
   "customAgents": [],
   "filesTouched": [],
   "gitSyncStatus": null,
   "hasParallelFlow": false,
   "id": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
   "interruptedReason": null,
   "isInterrupted": false,
   "isSimulated": false,
   "lanesLoaded": true,
   "pendingPlans": [],
   "pinned": false,
   "projectName": "project",
   "projectPath": "/tmp/fixture/project",
   "selectedModel": "claude-cli:fake-pm",
   "source": "claude-cli",
   "status": "completed",
   "subagentLanes": [],
   "title": "[[FAKE sleep=1]] [[FAKE ok]] xin chào",
   "totalCacheTokens": 0,
   "totalInputTokens": 20,
   "totalOutputTokens": 66,
   "updatedAt": "2026-12-23T11:40:44.588Z"
  },
  "stream": {
   "activeStepType": "done",
   "awaitingAnswer": false,
   "backgroundTasks": [],
   "conversationId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
   "error": "",
   "isRunning": false,
   "model": "claude-cli:fake-pm",
   "permissionRequest": null,
   "projectPath": "/tmp/fixture/project",
   "provider": "claude-cli",
   "startedAt": "2026-12-23T11:40:44.586003801+00:00",
   "streamingText": "FAKE-REPLY ok\n<muop-report>{\"status\": \"done\", \"summary\": \"fake ok\", \"filesChanged\": [], \"checks\": [\"fake\"], \"issues\": []}</muop-report>",
   "thinkingText": "",
   "thinkingTokens": 0,
   "userPrompt": "[[FAKE ok]] lượt hai",
   "verificationUrl": ""
  },
  "throughCursor": "8d3ffaed-9ba8-455a-ab1f-6aa9a6ffdc2a:5",
  "upserts": [
   {
    "agentName": "Coordinator",
    "cacheReadTokens": 0,
    "content": "FAKE-REPLY ok\n<muop-report>{\"status\": \"done\", \"summary\": \"fake ok\", \"filesChanged\": [], \"checks\": [\"fake\"], \"issues\": []}</muop-report>",
    "createdAt": "2026-12-23T11:40:43.691Z",
    "imageCount": 0,
    "imageUrls": [],
    "inputTokens": 10,
    "memberId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
    "model": "fake-pm",
    "outputTokens": 33,
    "phase": "completed",
    "provider": "claude-cli",
    "source": "MODEL",
    "status": "DONE",
    "stepId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b:00000000000000000001:2026-12-23T11:40:43.691000000Z",
    "stepIndex": 1,
    "thinking": "",
    "toolCalls": [],
    "type": "PLANNER_RESPONSE",
    "vietnameseDetail": "",
    "vietnameseTitle": "Phản hồi của Claude Code"
   },
   {
    "agentName": "user",
    "cacheReadTokens": 0,
    "clientMessageId": "fx-2",
    "content": "[[FAKE ok]] lượt hai",
    "createdAt": "2026-12-23T11:40:44.587Z",
    "imageCount": 0,
    "imageUrls": [],
    "inputTokens": 0,
    "memberId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
    "model": "",
    "outputTokens": 0,
    "phase": "completed",
    "source": "USER_EXPLICIT",
    "status": "DONE",
    "stepId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b:00000000000000000002:2026-12-23T11:40:44.587000000Z",
    "stepIndex": 2,
    "thinking": "",
    "toolCalls": [],
    "type": "USER_INPUT",
    "vietnameseDetail": "",
    "vietnameseTitle": "Yêu cầu của người dùng"
   },
   {
    "agentName": "Coordinator",
    "cacheReadTokens": 0,
    "content": "FAKE-REPLY ok\n<muop-report>{\"status\": \"done\", \"summary\": \"fake ok\", \"filesChanged\": [], \"checks\": [\"fake\"], \"issues\": []}</muop-report>",
    "createdAt": "2026-12-23T11:40:44.588Z",
    "imageCount": 0,
    "imageUrls": [],
    "inputTokens": 10,
    "memberId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
    "model": "fake-pm",
    "outputTokens": 33,
    "phase": "completed",
    "provider": "claude-cli",
    "source": "MODEL",
    "status": "DONE",
    "stepId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b:00000000000000000003:2026-12-23T11:40:44.588000000Z",
    "stepIndex": 3,
    "thinking": "",
    "toolCalls": [],
    "type": "PLANNER_RESPONSE",
    "vietnameseDetail": "",
    "vietnameseTitle": "Phản hồi của Claude Code"
   }
  ]
 },
 "syncExpired": {
  "error": "Phiên đồng bộ đã hết hạn. Vui lòng kết nối lại.",
  "errorCode": "sync_expired",
  "ok": false
 },
 "syncLatestPage": {
  "hasMore": false,
  "mode": "latest",
  "ok": true,
  "removedStepIds": [],
  "rootId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
  "session": {
   "availableAgents": [],
   "commandsRun": [],
   "contextModel": "",
   "contextTokens": 0,
   "createdAt": "2026-12-23T11:40:42.688Z",
   "currentPhase": "running",
   "customAgents": [],
   "filesTouched": [],
   "gitSyncStatus": null,
   "hasParallelFlow": false,
   "id": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
   "interruptedReason": null,
   "isInterrupted": false,
   "isSimulated": false,
   "lanesLoaded": true,
   "pendingPlans": [],
   "pinned": false,
   "projectName": "project",
   "projectPath": "/tmp/fixture/project",
   "selectedModel": "claude-cli:fake-pm",
   "source": "claude-cli",
   "status": "running",
   "subagentLanes": [],
   "title": "[[FAKE sleep=1]] [[FAKE ok]] xin chào",
   "totalCacheTokens": 0,
   "totalInputTokens": 0,
   "totalOutputTokens": 0,
   "updatedAt": "2026-12-23T11:40:42.688Z"
  },
  "stream": {
   "activeStepType": "agent_response",
   "awaitingAnswer": false,
   "backgroundTasks": [],
   "conversationId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
   "error": "",
   "isRunning": true,
   "model": "claude-cli:fake-pm",
   "permissionRequest": null,
   "projectPath": "/tmp/fixture/project",
   "provider": "claude-cli",
   "startedAt": "2026-12-23T11:40:42.600278593+00:00",
   "streamingText": "đang giữ lượt",
   "thinkingText": "",
   "thinkingTokens": 0,
   "userPrompt": "[[FAKE sleep=1]] [[FAKE ok]] xin chào",
   "verificationUrl": ""
  },
  "throughCursor": "8d3ffaed-9ba8-455a-ab1f-6aa9a6ffdc2a:1",
  "upserts": [
   {
    "agentName": "user",
    "cacheReadTokens": 0,
    "clientMessageId": "fx-1",
    "content": "[[FAKE sleep=1]] [[FAKE ok]] xin chào",
    "createdAt": "2026-12-23T11:40:42.688Z",
    "imageCount": 0,
    "imageUrls": [],
    "inputTokens": 0,
    "memberId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
    "model": "",
    "outputTokens": 0,
    "phase": "completed",
    "source": "USER_EXPLICIT",
    "status": "DONE",
    "stepId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b:00000000000000000000:2026-12-23T11:40:42.688000000Z",
    "stepIndex": 0,
    "thinking": "",
    "toolCalls": [],
    "type": "USER_INPUT",
    "vietnameseDetail": "",
    "vietnameseTitle": "Yêu cầu của người dùng"
   }
  ]
 },
 "updates": [
  {
   "fromCursor": "8d3ffaed-9ba8-455a-ab1f-6aa9a6ffdc2a:1",
   "removedStepIds": [],
   "rootId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
   "session": {
    "availableAgents": [],
    "commandsRun": [],
    "contextModel": "claude-cli:fake-pm",
    "contextTokens": 10,
    "createdAt": "2026-12-23T11:40:42.688Z",
    "currentPhase": "completed",
    "customAgents": [],
    "filesTouched": [],
    "gitSyncStatus": null,
    "hasParallelFlow": false,
    "id": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
    "interruptedReason": null,
    "isInterrupted": false,
    "isSimulated": false,
    "lanesLoaded": true,
    "pendingPlans": [],
    "pinned": false,
    "projectName": "project",
    "projectPath": "/tmp/fixture/project",
    "selectedModel": "claude-cli:fake-pm",
    "source": "claude-cli",
    "status": "completed",
    "subagentLanes": [],
    "title": "[[FAKE sleep=1]] [[FAKE ok]] xin chào",
    "totalCacheTokens": 0,
    "totalInputTokens": 10,
    "totalOutputTokens": 33,
    "updatedAt": "2026-12-23T11:40:43.691Z"
   },
   "toCursor": "8d3ffaed-9ba8-455a-ab1f-6aa9a6ffdc2a:2",
   "upserts": [
    {
     "agentName": "Coordinator",
     "cacheReadTokens": 0,
     "content": "FAKE-REPLY ok\n<muop-report>{\"status\": \"done\", \"summary\": \"fake ok\", \"filesChanged\": [], \"checks\": [\"fake\"], \"issues\": []}</muop-report>",
     "createdAt": "2026-12-23T11:40:43.691Z",
     "imageCount": 0,
     "imageUrls": [],
     "inputTokens": 10,
     "memberId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
     "model": "fake-pm",
     "outputTokens": 33,
     "phase": "completed",
     "provider": "claude-cli",
     "source": "MODEL",
     "status": "DONE",
     "stepId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b:00000000000000000001:2026-12-23T11:40:43.691000000Z",
     "stepIndex": 1,
     "thinking": "",
     "toolCalls": [],
     "type": "PLANNER_RESPONSE",
     "vietnameseDetail": "",
     "vietnameseTitle": "Phản hồi của Claude Code"
    }
   ]
  }
 ],
 "watchDeltaAck": {
  "mode": "delta",
  "ok": true,
  "rootId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
  "syncId": "e3e5c820-0850-4d9e-8660-bfc5f708811b",
  "throughCursor": "8d3ffaed-9ba8-455a-ab1f-6aa9a6ffdc2a:5",
  "viewId": "fx-v2"
 },
 "watchLatestAck": {
  "mode": "latest",
  "ok": true,
  "rootId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
  "syncId": "0ce2c2e3-23af-4bbd-87f4-93f4bd0e4295",
  "throughCursor": "8d3ffaed-9ba8-455a-ab1f-6aa9a6ffdc2a:1",
  "viewId": "fx-view"
 },
 "watchNotFound": {
  "error": "Hội thoại không tồn tại hoặc đã bị ẩn.",
  "errorCode": "not_found",
  "ok": false,
  "rootId": "khong-co",
  "viewId": "fx-v4"
 },
 "watchResetAck": {
  "mode": "latest",
  "ok": true,
  "reason": "Mốc đồng bộ không còn hợp lệ. Đã lấy trang mới nhất.",
  "resetRequired": true,
  "rootId": "823fdcf6-e0da-4b74-ae87-4772c8047e4b",
  "syncId": "0bf2cf1f-a5a6-4871-89de-5ec6ea67f420",
  "throughCursor": "8d3ffaed-9ba8-455a-ab1f-6aa9a6ffdc2a:5",
  "viewId": "fx-v3"
 }
}
''';

Map<String, dynamic> _fx(String key) {
  final all = jsonDecode(_fixtureJson) as Map<String, dynamic>;
  return Map<String, dynamic>.from(all[key] as Map);
}

List<Map<String, dynamic>> _fxList(String key) {
  final all = jsonDecode(_fixtureJson) as Map<String, dynamic>;
  return [
    for (final e in all[key] as List) Map<String, dynamic>.from(e as Map),
  ];
}

class _Fake implements SocketTransport {
  _Fake();

  final bool _connected = true;
  final _status = StreamController<bool>.broadcast(sync: true);
  final _connect = StreamController<void>.broadcast(sync: true);
  final _events = <String, StreamController<dynamic>>{};
  final ackCalls = <(String, dynamic)>[];
  final emitted = <(String, dynamic)>[];
  Future<dynamic> Function(String event, dynamic data)? onAck;

  @override
  String get connectedBaseUrl => 'http://127.0.0.1:8787';

  @override
  bool get connected => _connected;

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
    if (_connected) emitted.add((event, data));
  }

  @override
  Future<dynamic> emitWithAck(String event, dynamic data) {
    ackCalls.add((event, data));
    final handler = onAck;
    if (!_connected || handler == null) {
      return Future.error('không có handler cho $event');
    }
    return handler(event, data);
  }

  void dispatch(String event, dynamic payload) =>
      _events[event]?.add(jsonDecode(jsonEncode(payload)));

  Future<void> close() async {
    await _status.close();
    await _connect.close();
    for (final c in _events.values) {
      await c.close();
    }
  }
}

Future<void> _flush([int turns = 10]) async {
  for (var i = 0; i < turns; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

/// Chuyển payload sync thật thành trang như `SessionRepositoryImpl` làm.
ConversationSyncPage _page(Map<String, dynamic> json) =>
    ConversationSyncPage.fromJson(json, httpStatus: 200);

void main() {
  group('Payload thật của server → model Flutter', () {
    test('ACK conversation:watch (latest) đọc đủ trường, cursor dạng <thế hệ>:<phiên bản>', () {
      final ack = ConversationWatchAck.fromJson(_fx('watchLatestAck'));
      expect(ack.ok, isTrue);
      expect(ack.mode, 'latest');
      expect(ack.rootId, isNotEmpty);
      expect(ack.viewId, 'fx-view');
      expect(ack.syncId, isNotEmpty);
      expect(ack.resetRequired, isFalse);
      expect(
        RegExp(r'^[0-9a-f-]{36}:\d+$').hasMatch(ack.throughCursor),
        isTrue,
        reason: 'cursor thật: ${ack.throughCursor}',
      );
    });

    test('trang cuối của latest: bước người dùng mang stepId + clientMessageId, session và stream đọc được', () {
      final raw = _fx('syncLatestPage');
      final page = _page(raw);
      expect(page.ok, isTrue);
      expect(page.mode, 'latest');
      expect(page.hasMore, isFalse);
      expect(page.nextPageToken, isNull);
      expect(page.removedStepIds, isEmpty);
      expect(page.upserts, hasLength(1));
      final step = page.upserts.single;
      expect(step.type, 'USER_INPUT');
      expect(step.stepId, startsWith('${page.rootId}:'));
      expect(step.clientMessageId, 'fx-1');
      expect(page.session?.id, page.rootId);
      expect(page.session?.projectName, 'project');
      expect(page.hasStream, isTrue);
      expect(page.stream?.isRunning, isTrue);
      expect(page.stream?.streamingText, isNotEmpty);
      // Trường `steps` không có trong metadata server gửi: Flutter không được tự nhận bước từ đó.
      expect((raw['session'] as Map).containsKey('steps'), isFalse);
    });

    test(
      'ACK delta + trang delta: chế độ delta, không resetRequired, có bước mới',
      () {
        final ack = ConversationWatchAck.fromJson(_fx('watchDeltaAck'));
        expect(ack.ok, isTrue);
        expect(ack.mode, 'delta');
        expect(ack.resetRequired, isFalse);
        final page = _page(_fx('syncDeltaPage'));
        expect(page.mode, 'delta');
        expect(page.upserts, isNotEmpty);
        expect(
          page.upserts.map((s) => s.stepId).toSet(),
          hasLength(page.upserts.length),
        );
        expect(page.throughCursor, ack.throughCursor);
      },
    );

    test('ACK resetRequired (cursor hỏng) và not_found đọc đúng mã', () {
      final reset = ConversationWatchAck.fromJson(_fx('watchResetAck'));
      expect(reset.ok, isTrue);
      expect(reset.resetRequired, isTrue);
      expect(reset.mode, 'latest');
      expect(reset.reason, isNotEmpty);
      final gone = ConversationWatchAck.fromJson(_fx('watchNotFound'));
      expect(gone.ok, isFalse);
      expect(gone.errorCode, 'not_found');
      final expired = _page(_fx('syncExpired'));
      expect(expired.ok, isFalse);
      expect(expired.errorCode, 'sync_expired');
    });

    test('conversation:update nối tiếp cursor trang cuối; mang session, không mang stream', () {
      final latest = ConversationWatchAck.fromJson(_fx('watchLatestAck'));
      final events = [
        for (final e in _fxList('updates')) ConversationUpdateEvent.fromJson(e),
      ];
      expect(events, isNotEmpty);
      expect(events.first.fromCursor, latest.throughCursor);
      for (var i = 1; i < events.length; i++) {
        expect(events[i].fromCursor, events[i - 1].toCursor);
      }
      expect(events.every((e) => e.rootId == latest.rootId), isTrue);
      expect(events.last.session, isNotNull);
      expect(events.last.hasStream, isFalse);
    });

    test(
      'conversation:stream: streamSeq tăng, turnId ổn định, stream đọc được',
      () {
        final frames = [
          for (final e in _fxList('streams'))
            ConversationStreamEvent.fromJson(e),
        ];
        expect(frames, isNotEmpty);
        expect(frames.every((f) => f.turnId.isNotEmpty), isTrue);
        expect(frames.map((f) => f.turnId).toSet(), hasLength(1));
        final seqs = frames.map((f) => f.streamSeq).toList();
        expect(seqs, [...seqs]..sort());
        expect(frames.every((f) => f.stream != null), isTrue);
      },
    );

    test('ACK conversation:head đọc throughCursor', () {
      final head = ConversationHeadAck.fromJson(_fx('head'));
      expect(head.ok, isTrue);
      expect(head.throughCursor, matches(r'^[0-9a-f-]{36}:\d+$'));
    });
  });

  group('Gửi tin: phản hồi thật → vòng đời widget tạm (mục 5)', () {
    ChatSendResult parse(Map<String, dynamic> m, {int http = 200}) =>
        ChatSendResult.fromJson(m, httpStatus: http);

    test('accepted có conversationId/rootId: xóa widget ngay, dùng rootId để vào room', () {
      final r = parse(_fx('sendAccepted'));
      expect(r.status, ChatSendStatus.accepted);
      expect(r.isAccepted, isTrue);
      expect(r.isWaitingForRoomId, isFalse);
      expect(r.effectiveRoomId, r.rootId);
      expect(r.clientMessageId, 'fx-1');
      expect(r.needsStatusLookup, isFalse);
    });

    test(
      'message-status: found → accepted; mã lạ → unknown, chỉ được tra cứu lại',
      () {
        final found = parse(_fx('statusFound'));
        expect(found.status, ChatSendStatus.accepted);
        expect(found.effectiveRoomId, isNotEmpty);
        final unknown = parse(_fx('statusUnknown'));
        expect(unknown.status, ChatSendStatus.unknown);
        expect(unknown.needsStatusLookup, isTrue);
        expect(unknown.isDefinitiveFailure, isFalse);
      },
    );

    test(
      'lỗi chắc chắn (HTTP 400, status=failed): giữ widget lỗi để thử lại',
      () {
        final r = parse(_fx('sendFailed'), http: 400);
        expect(r.status, ChatSendStatus.failed);
        expect(r.isDefinitiveFailure, isTrue);
        expect(r.error, isNotEmpty);
        expect(r.needsStatusLookup, isFalse);
      },
    );

    test('KNOWN_GAP: xung đột mã (retryable=false, errorCode=clientMessageConflict) vẫn bị coi là lỗi thử lại được', () {
      // Server báo `retryable:false` + `errorCode:clientMessageConflict` (phải dùng mã mới). `ChatSendResult` đã giữ
      // `errorCode` (thêm cho khóa chat PM) nhưng vẫn không có trường `retryable`, nên UI chỉ thấy `failed` và nút
      // "Thử lại" dùng lại cùng mã → luôn xung đột. Thực tế khó gặp (app sinh mã mới cho mỗi ý định gửi, retry giữ
      // nguyên nội dung). Khi thêm `retryable`, đổi test này.
      final raw = _fx('sendConflict');
      expect(raw['retryable'], isFalse);
      expect(raw['errorCode'], 'clientMessageConflict');
      final r = parse(raw, http: 400);
      expect(r.isDefinitiveFailure, isTrue);
      expect(r.toJson()['errorCode'], 'clientMessageConflict');
      expect(r.toJson().containsKey('retryable'), isFalse);
    });
  });

  group('Controller với payload thật', () {
    test('hai ChatView (hai transport) cùng nhận một lô sự kiện: chỉ view đúng room áp dụng', () async {
      final latest = _fx('watchLatestAck');
      final rootA = latest['rootId'] as String;
      const rootB = 'root-b-other';
      final update = _fxList('updates').first;

      Future<(ConversationSyncController, _Fake)> open(
        String root,
        String cursor,
      ) async {
        final gateway = _Fake();
        addTearDown(gateway.close);
        gateway.onAck = (event, data) async {
          if (event == 'conversation:watch') {
            return {
              'ok': true,
              'rootId': root,
              'viewId': (data as Map)['viewId'],
              'mode': 'latest',
              'throughCursor': cursor,
              'syncId': 'sync-$root',
            };
          }
          return {'ok': true, 'rootId': root, 'throughCursor': cursor};
        };
        final controller = ConversationSyncController(
          gateway: gateway,
          serverAddress: 'http://127.0.0.1:8787',
          fetchSyncPage:
              ({required address, required syncId, pageToken}) async {
                final raw = Map<String, dynamic>.from(_fx('syncLatestPage'));
                raw['rootId'] = root;
                raw['throughCursor'] = cursor;
                raw['stream'] = null;
                return _page(raw);
              },
          streamFlushInterval: Duration.zero,
        );
        addTearDown(controller.dispose);
        await controller.openConversation(root);
        return (controller, gateway);
      }

      final (a, ga) = await open(rootA, latest['throughCursor'] as String);
      final (b, gb) = await open(rootB, 'gen-b:1');
      expect(a.phase, ConversationSyncPhase.synced);
      expect(b.phase, ConversationSyncPhase.synced);

      // Server chỉ gửi vào room A, nhưng ép cả hai transport nhận để kiểm tra lớp phòng thủ phía client.
      ga.dispatch('conversation:update', update);
      gb.dispatch('conversation:update', update);
      await _flush();
      expect(a.cursor, update['toCursor']);
      expect(
        b.cursor,
        'gen-b:1',
        reason: 'view B không được tiến cursor bởi update của room A',
      );
      expect(b.phase, ConversationSyncPhase.synced);

      final frame = _fxList('streams').first;
      gb.dispatch('conversation:stream', frame);
      await _flush();
      expect(
        b.activeStream,
        isNull,
        reason: 'stream của room A lọt vào view B',
      );
    });

    test('mở chat trắng: rời room bằng đúng viewId, không đăng ký room nào và bỏ qua mọi sự kiện chi tiết', () async {
      final gateway = _Fake();
      addTearDown(gateway.close);
      final latest = _fx('watchLatestAck');
      gateway.onAck = (event, data) async => {
        'ok': true,
        'rootId': latest['rootId'],
        'viewId': (data as Map)['viewId'],
        'mode': 'latest',
        'throughCursor': latest['throughCursor'],
        'syncId': 's',
      };
      final controller = ConversationSyncController(
        gateway: gateway,
        serverAddress: 'http://127.0.0.1:8787',
        fetchSyncPage: ({required address, required syncId, pageToken}) async =>
            _page(_fx('syncLatestPage')),
        streamFlushInterval: Duration.zero,
      );
      addTearDown(controller.dispose);
      await controller.openConversation(latest['rootId'] as String);
      final watchView = (gateway.ackCalls.first.$2 as Map)['viewId'];
      final watchesBefore = gateway.ackCalls.length;

      controller.enterNewConversation();
      expect(controller.phase, ConversationSyncPhase.blank);
      final unwatch = gateway.emitted
          .where((e) => e.$1 == 'conversation:unwatch')
          .toList();
      expect(unwatch, hasLength(1));
      expect((unwatch.single.$2 as Map)['viewId'], watchView);

      final stepsBefore = controller.steps.length;
      gateway.dispatch('conversation:update', _fxList('updates').first);
      gateway.dispatch('conversation:stream', _fxList('streams').first);
      await _flush();
      expect(
        gateway.ackCalls.length,
        watchesBefore,
        reason: 'chat trắng không được watch/head thêm',
      );
      expect(controller.cursor, isNull);
      expect(controller.activeStream, isNull);
      expect(controller.steps.length <= stepsBefore, isTrue);
    });

    test('A → B với update của A đến trước ACK của B: kết thúc synced đúng B (không nhiễm bước của A)', () async {
      // Cursor có thế hệ riêng của mỗi root nên update lạc phòng không nối được → phải rơi vào bù, không áp dụng.
      final latest = _fx('watchLatestAck');
      final rootA = latest['rootId'] as String;
      const rootB = 'root-b-late';
      final gateway = _Fake();
      addTearDown(gateway.close);
      final ackB = Completer<Map<String, dynamic>>();
      var watches = 0;
      gateway.onAck = (event, data) async {
        final req = data as Map;
        if (event == 'conversation:watch') {
          watches++;
          if (req['conversationId'] == rootA) {
            return {
              'ok': true,
              'rootId': rootA,
              'viewId': req['viewId'],
              'mode': 'latest',
              'throughCursor': latest['throughCursor'],
              'syncId': 'sa',
            };
          }
          final base = await ackB.future;
          return {...base, 'viewId': req['viewId']};
        }
        final viewingA = req['conversationId'] == rootA;
        return viewingA
            ? {
                'ok': true,
                'rootId': rootA,
                'throughCursor': latest['throughCursor'],
              }
            : {'ok': true, 'rootId': rootB, 'throughCursor': 'gen-b:1'};
      };
      final controller = ConversationSyncController(
        gateway: gateway,
        serverAddress: 'http://127.0.0.1:8787',
        fetchSyncPage: ({required address, required syncId, pageToken}) async {
          if (syncId == 'sa') return _page(_fx('syncLatestPage'));
          final raw = Map<String, dynamic>.from(_fx('syncLatestPage'));
          raw['rootId'] = rootB;
          raw['throughCursor'] = 'gen-b:1';
          raw['upserts'] = <dynamic>[];
          raw['session'] = {
            ...(raw['session'] as Map),
            'id': rootB,
            'title': 'B',
          };
          return _page(raw);
        },
        streamFlushInterval: Duration.zero,
      );
      addTearDown(controller.dispose);
      await controller.openConversation(rootA);
      expect(controller.phase, ConversationSyncPhase.synced);

      final open = controller.openConversation(rootB);
      await _flush();
      // Update của A đến trong lúc chờ ACK của B (rootId của B chưa biết)
      gateway.dispatch('conversation:update', _fxList('updates').first);
      ackB.complete({
        'ok': true,
        'rootId': rootB,
        'mode': 'latest',
        'throughCursor': 'gen-b:1',
        'syncId': 'sb',
      });
      await open;
      await _flush();
      expect(controller.rootId, rootB);
      expect(controller.phase, ConversationSyncPhase.synced);
      expect(controller.steps, isEmpty, reason: 'bước của A lọt vào B');
      expect(controller.cursor, 'gen-b:1');
      // Đúng một watch cho A và một cho B: update lạc phòng không kéo thêm lượt đồng bộ bù.
      expect(watches, 2);
    });
  });
}
