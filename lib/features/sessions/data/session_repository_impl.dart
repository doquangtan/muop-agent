import 'dart:async';
import 'dart:convert';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/json_utils.dart';
import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/network/server_action.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_repository.dart';
import 'package:muop_agent/features/sessions/domain/session_share.dart';

class SessionRepositoryImpl implements SessionRepository {
  final SocketTransport _gateway;
  SessionRepositoryImpl(this._gateway) {
    _gateway.on('sessions:list').listen((data) {
      if (_sessionsListController.isClosed &&
          _sessionsSummaryListController.isClosed) {
        return;
      }
      try {
        final map = asJsonMap(data);
        if (map == null) return;
        final list = <ConversationSession>[];
        final summaries = <SessionSummary>[];
        if (map['sessions'] is List) {
          for (final item in map['sessions'] as List) {
            if (item is Map) {
              final itemMap = Map<String, dynamic>.from(item);
              summaries.add(SessionSummary.fromJson(itemMap));
              if (!_sessionsListController.isClosed) {
                list.add(ConversationSession.fromJson(itemMap));
              }
            }
          }
        }
        if (!_sessionsSummaryListController.isClosed) {
          _sessionsSummaryListController.add(summaries);
        }
        if (!_sessionsListController.isClosed) {
          _sessionsListController.add(list);
        }
      } catch (_) {}
    });
    _gateway.on('session:summary').listen((data) {
      if (_sessionSummaryController.isClosed || data == null) return;
      try {
        final map = asJsonMap(data);
        if (map == null) return;
        final raw = map['summary'] is Map
            ? Map<String, dynamic>.from(map['summary'] as Map)
            : map;
        if ('${raw['id'] ?? ''}'.isEmpty) return;
        _sessionSummaryController.add(SessionSummary.fromJson(raw));
      } catch (_) {}
    });
    _gateway.on('meta:update').listen((data) {
      if (_metaController.isClosed) return;
      try {
        final map = asJsonMap(data);
        if (map != null) _metaController.add(ServerMeta.fromJson(map));
      } catch (_) {}
    });
    _gateway.on('session:removed').listen((data) {
      if (_sessionRemovedController.isClosed) return;
      try {
        final map = asJsonMap(data);
        final id = map?['id'];
        if (id is String && id.isNotEmpty) _sessionRemovedController.add(id);
      } catch (_) {}
    });
    // Payload là quota của mọi provider, nhưng màn hình tự gọi REST theo provider của nó:
    // event chỉ báo "có thay đổi", không mang dữ liệu.
    _gateway.on('quotas:update').listen((data) {
      if (_quotasChangedController.isClosed || data == null) return;
      _quotasChangedController.add(null);
    });
    _gateway.connectEvents.listen((_) => _requestSyncOn());
  }

  final StreamController<List<ConversationSession>> _sessionsListController =
      StreamController<List<ConversationSession>>.broadcast();

  final StreamController<List<SessionSummary>> _sessionsSummaryListController =
      StreamController<List<SessionSummary>>.broadcast();

  final StreamController<SessionSummary> _sessionSummaryController =
      StreamController<SessionSummary>.broadcast();

  final StreamController<ServerMeta> _metaController =
      StreamController<ServerMeta>.broadcast();

  final StreamController<String> _sessionRemovedController =
      StreamController<String>.broadcast();

  final StreamController<void> _quotasChangedController =
      StreamController<void>.broadcast();

  /// Tóm tắt toàn bộ conversation (`sessions:list`), không kèm steps
  @override
  Stream<List<ConversationSession>> get sessionsListStream =>
      _sessionsListController.stream;

  /// Danh sách tóm tắt sidebar (`sessions:list`) dưới dạng [SessionSummary]
  @override
  Stream<List<SessionSummary>> get sessionsSummaryListStream =>
      _sessionsSummaryListController.stream;

  /// Cập nhật tóm tắt từng conversation riêng lẻ (`session:summary`) cho sidebar
  @override
  Stream<SessionSummary> get sessionSummaryStream =>
      _sessionSummaryController.stream;

  /// Metadata server: project, model, máy chủ (`meta:update`)
  @override
  Stream<ServerMeta> get metaStream => _metaController.stream;

  /// Kênh `streams:update` cũ đã bỏ; ChatView dùng `conversation:stream` theo room.
  @override
  Stream<Map<String, ChatTurnStreamState>> get activeStreamsStream =>
      const Stream.empty();

  /// Id conversation vừa bị xoá khỏi đĩa (`session:removed`)
  @override
  Stream<String> get sessionRemovedStream => _sessionRemovedController.stream;

  /// Kênh `session:update` cũ đã bỏ; ChatView dùng `conversation:update`, sidebar dùng `session:summary`.
  @override
  Stream<ConversationSession> get sessionUpdateStream => const Stream.empty();

  @override
  Stream<void> get quotasChangedStream => _quotasChangedController.stream;

  /// Kênh `fileschange` cũ đã bỏ; `filesTouched` nằm trong `conversation:update` của room.
  @override
  Stream<ConversationSession> get filesChangeStream => const Stream.empty();

  /// Đã thay bằng `conversation:watch` trong [ConversationSyncController].
  @override
  void joinConversation(String conversationId) {}

  /// Đã thay bằng `conversation:unwatch` trong [ConversationSyncController].
  @override
  void leaveConversation(String conversationId) {}

  /// Danh sách conversation qua HTTP `/api/sessions` (dùng khi socket chưa kết nối)
  @override
  Future<List<ConversationSession>?> fetchRemoteSessions(String address) async {
    final map = await restGetJson(address, '/api/sessions');
    if (map == null || map['sessions'] is! List) return null;
    return [
      for (final item in map['sessions'] as List)
        if (item is Map)
          ConversationSession.fromJson(Map<String, dynamic>.from(item)),
    ];
  }

  /// Danh sách tóm tắt sidebar qua HTTP `/api/sessions` dưới dạng [SessionSummary]
  @override
  Future<List<SessionSummary>?> fetchRemoteSessionSummaries(
    String address,
  ) async {
    final map = await restGetJson(address, '/api/sessions');
    if (map == null || map['sessions'] is! List) return null;
    return [
      for (final item in map['sessions'] as List)
        if (item is Map)
          SessionSummary.fromJson(Map<String, dynamic>.from(item)),
    ];
  }

  /// Lấy một trang đồng bộ hội thoại theo `syncId` qua HTTP `GET /api/conversation/sync`.
  @override
  Future<ConversationSyncPage?> fetchConversationSyncPage({
    required String address,
    required String syncId,
    String? pageToken,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    final uri = Uri.parse('$baseUrl/api/conversation/sync').replace(
      queryParameters: {
        'syncId': syncId,
        if (pageToken != null && pageToken.isNotEmpty) 'pageToken': pageToken,
      },
    );
    try {
      final reply = await httpRequest(
        'GET',
        uri,
        timeout: const Duration(seconds: 15),
      );
      Map<String, dynamic>? map;
      if (reply.text.isNotEmpty) {
        final decoded = jsonDecode(reply.text);
        if (decoded is Map) {
          map = Map<String, dynamic>.from(decoded);
        }
      }
      if (map != null) {
        final page = ConversationSyncPage.fromJson(
          map,
          httpStatus: reply.status,
        );
        if (reply.status >= 200 && reply.status < 300) {
          return page;
        }
        return ConversationSyncPage(
          ok: false,
          rootId: page.rootId,
          mode: page.mode,
          throughCursor: page.throughCursor,
          error: page.error.isNotEmpty
              ? page.error
              : 'Lỗi đồng bộ hội thoại (HTTP ${reply.status})',
          errorCode: page.errorCode,
          resetRequired: page.resetRequired,
          reason: page.reason,
          httpStatus: reply.status,
        );
      }
      return ConversationSyncPage(
        ok: false,
        error: 'Lỗi đồng bộ hội thoại (HTTP ${reply.status})',
        httpStatus: reply.status,
      );
    } catch (_) {
      return null;
    }
  }

  /// Metadata server qua HTTP `/api/meta`
  @override
  Future<ServerActionResult> deleteConversation({
    required String address,
    required String conversationId,
  }) {
    return postServerAction(
      Uri.parse('${normalizeBaseUrl(address)}/api/conversation/delete'),
      {'conversationId': conversationId},
      failureMessage: 'Không xóa được conversation',
    );
  }

  @override
  Future<CleanOldConversationsResult> cleanOldConversations({
    required String address,
    int olderThanDays = 30,
    bool dryRun = false,
  }) async {
    const failureMessage = 'Không dọn được conversation cũ';
    try {
      final reply = await httpRequest(
        'POST',
        Uri.parse('${normalizeBaseUrl(address)}/api/conversation/clean'),
        json: {'olderThanDays': olderThanDays, 'dryRun': dryRun},
        timeout: const Duration(seconds: 25),
      );
      Map<String, dynamic>? map;
      try {
        final decoded = jsonDecode(reply.text);
        if (decoded is Map<String, dynamic>) map = decoded;
      } catch (_) {}
      final ok =
          reply.status >= 200 && reply.status < 300 && map?['ok'] == true;
      if (ok) {
        final rawIds = map?['cleanedIds'];
        final ids = rawIds is List
            ? rawIds.map((e) => '$e').where((e) => e.isNotEmpty).toList()
            : const <String>[];
        final count = (map?['cleanedCount'] as num?)?.toInt() ?? ids.length;
        final days = (map?['olderThanDays'] as num?)?.toInt() ?? olderThanDays;
        return CleanOldConversationsResult(
          ok: true,
          cleanedCount: count,
          cleanedIds: ids,
          olderThanDays: days,
          dryRun: map?['dryRun'] == true || dryRun,
          message: map?['message'] as String? ?? '',
        );
      }
      final serverError = map?['error'] as String? ?? '';
      return CleanOldConversationsResult(
        ok: false,
        olderThanDays: olderThanDays,
        dryRun: dryRun,
        error: serverError.isNotEmpty ? serverError : failureMessage,
      );
    } catch (_) {
      return CleanOldConversationsResult(
        ok: false,
        olderThanDays: olderThanDays,
        dryRun: dryRun,
        error: '$failureMessage (không kết nối được máy chủ)',
      );
    }
  }

  @override
  Future<ServerActionResult> setConversationTitle({
    required String address,
    required String conversationId,
    required String title,
  }) {
    return postServerAction(
      Uri.parse('${normalizeBaseUrl(address)}/api/conversation/title'),
      {'conversationId': conversationId, 'title': title},
      failureMessage: 'Không lưu được tiêu đề',
    );
  }

  @override
  Future<ServerActionResult> setConversationPinned({
    required String address,
    required String conversationId,
    required bool pinned,
  }) {
    return postServerAction(
      Uri.parse('${normalizeBaseUrl(address)}/api/conversation/pin'),
      {'conversationId': conversationId, 'pinned': pinned},
      failureMessage: pinned
          ? 'Không ghim được conversation'
          : 'Không bỏ ghim được conversation',
    );
  }

  @override
  Future<ServerMeta?> fetchRemoteMeta(String address) async {
    final map = await restGetJson(address, '/api/meta');
    if (map == null || map.containsKey('error')) return null;
    return ServerMeta.fromJson(map);
  }

  /// Các lượt đang chạy qua HTTP `/api/streams`
  @override
  Future<Map<String, ChatTurnStreamState>?> fetchRemoteStreams(
    String address,
  ) async {
    final map = await restGetJson(address, '/api/streams');
    if (map == null) return null;
    return parseActiveStreams(map['activeStreams']);
  }

  /// Lấy chi tiết toàn bộ các steps của một session cụ thể qua HTTP `/api/session?id=...`
  @override
  Future<ConversationSession?> fetchSessionDetail({
    required String address,
    required String sessionId,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final reply = await httpRequest(
        'GET',
        Uri.parse('$baseUrl/api/session?id=$sessionId'),
        timeout: const Duration(seconds: 15),
      );
      if (reply.status == 200) {
        final map = jsonDecode(reply.text) as Map<String, dynamic>;
        return ConversationSession.fromJson(map);
      }
    } catch (_) {}
    return null;
  }

  /// Nạp một trang các bước cũ (AgentStep) phục vụ cuộn phân trang mượt mà
  @override
  Future<SessionStepsPageResult?> fetchSessionStepsPage({
    required String address,
    required String sessionId,
    int? beforeStepIndex,
    DateTime? beforeAt,
    int limit = 30,
  }) async {
    final baseUrl = normalizeBaseUrl(address);
    try {
      final uri = Uri.parse('$baseUrl/api/session/steps').replace(
        queryParameters: {
          'id': sessionId.trim(),
          if (beforeStepIndex != null && beforeStepIndex > 0)
            'beforeStep': beforeStepIndex.toString(),
          if (beforeAt != null) 'beforeAt': beforeAt.toUtc().toIso8601String(),
          'limit': limit.toString(),
        },
      );
      final reply = await httpRequest(
        'GET',
        uri,
        timeout: const Duration(seconds: 15),
      );
      if (reply.status == 200) {
        final map = jsonDecode(reply.text) as Map<String, dynamic>;
        return SessionStepsPageResult.fromJson(map);
      }
    } catch (_) {}
    return null;
  }

  @override
  Future<SessionSharePage?> fetchSessionSharePage({
    required String address,
    required String sessionId,
    required int fromStep,
    int page = 0,
    int limit = kSharePageSize,
  }) async {
    final url = buildShareUrl(
      baseUrl: normalizeBaseUrl(address),
      sessionId: sessionId,
      fromStep: fromStep,
      page: page,
      limit: limit,
    );
    try {
      final reply = await httpRequest(
        'GET',
        Uri.parse(url),
        timeout: const Duration(seconds: 20),
      );
      if (reply.status == 200) {
        return SessionSharePage.fromJson(
          jsonDecode(reply.text) as Map<String, dynamic>,
        );
      }
    } catch (_) {}
    return null;
  }

  @override
  void requestSync() {
    if (_gateway.connected) _requestSyncOn();
  }

  void _requestSyncOn() {
    _gateway.emit('request-sessions');
    _gateway.emit('request-meta');
  }
}
