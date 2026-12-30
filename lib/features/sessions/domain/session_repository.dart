import 'dart:async';

import 'package:muop_agent/core/network/server_action.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_share.dart';

/// Kết quả dọn các conversation cũ không ghim vào Thùng rác (`POST /api/conversation/clean`).
class CleanOldConversationsResult {
  const CleanOldConversationsResult({
    required this.ok,
    this.cleanedCount = 0,
    this.cleanedIds = const [],
    this.olderThanDays = 30,
    this.dryRun = false,
    this.message = '',
    this.error = '',
  });

  final bool ok;
  final int cleanedCount;
  final List<String> cleanedIds;
  final int olderThanDays;
  final bool dryRun;
  final String message;
  final String error;
}

/// Interface (domain) của feature sessions. Presentation chỉ phụ thuộc interface này.
abstract class SessionRepository {
  Stream<List<ConversationSession>> get sessionsListStream;

  /// Danh sách tóm tắt cho sidebar (`sessions:list`), tách riêng khỏi kho chi tiết.
  Stream<List<SessionSummary>> get sessionsSummaryListStream =>
      const Stream.empty();

  /// Cập nhật tóm tắt từng conversation riêng lẻ cho sidebar (`session:summary`).
  Stream<SessionSummary> get sessionSummaryStream => const Stream.empty();

  Stream<ServerMeta> get metaStream;

  Stream<Map<String, ChatTurnStreamState>> get activeStreamsStream;

  Stream<String> get sessionRemovedStream;

  Stream<ConversationSession> get sessionUpdateStream;

  /// Có thay đổi quota trên server (`quotas:update`). Dữ liệu quota lấy qua REST theo màn hình.
  Stream<void> get quotasChangedStream;

  Stream<ConversationSession> get filesChangeStream;

  void joinConversation(String conversationId);

  void leaveConversation(String conversationId);

  Future<List<ConversationSession>?> fetchRemoteSessions(String address);

  /// Danh sách tóm tắt sidebar qua HTTP `/api/sessions` (tách khỏi kho chi tiết).
  Future<List<SessionSummary>?> fetchRemoteSessionSummaries(
    String address,
  ) async => null;

  /// Một trang đồng bộ room hội thoại qua HTTP `GET /api/conversation/sync?syncId=...&pageToken=...`.
  Future<ConversationSyncPage?> fetchConversationSyncPage({
    required String address,
    required String syncId,
    String? pageToken,
  }) async => null;

  /// Xóa (ẩn) conversation khỏi muop. Chỉ thành công khi máy chủ xác nhận.
  Future<ServerActionResult> deleteConversation({
    required String address,
    required String conversationId,
  });

  /// Dọn các conversation quá [olderThanDays] ngày không tương tác, không ghim vào Thùng rác.
  Future<CleanOldConversationsResult> cleanOldConversations({
    required String address,
    int olderThanDays = 30,
    bool dryRun = false,
  }) async => const CleanOldConversationsResult(
    ok: false,
    error: 'Chưa hỗ trợ dọn conversation cũ',
  );

  Future<ServerActionResult> setConversationTitle({
    required String address,
    required String conversationId,
    required String title,
  });

  /// Ghim hoặc bỏ ghim conversation trong project (lưu trên máy chủ). Chỉ đổi trạng thái khi máy chủ xác nhận.
  Future<ServerActionResult> setConversationPinned({
    required String address,
    required String conversationId,
    required bool pinned,
  });

  Future<ServerMeta?> fetchRemoteMeta(String address);

  Future<Map<String, ChatTurnStreamState>?> fetchRemoteStreams(String address);

  Future<ConversationSession?> fetchSessionDetail({
    required String address,
    required String sessionId,
  });

  /// Trang bước cũ hơn. `beforeAt` (mốc thời gian của bước cũ nhất đang có) là con trỏ đúng cho conversation
  /// thuộc chuỗi nhiều thành viên; `beforeStepIndex` chỉ dùng cho conversation thường.
  Future<SessionStepsPageResult?> fetchSessionStepsPage({
    required String address,
    required String sessionId,
    int? beforeStepIndex,
    DateTime? beforeAt,
    int limit = 30,
  });

  /// Trang đầu của link chia sẻ (để biết tổng số trang và kiểm tra link dùng được)
  Future<SessionSharePage?> fetchSessionSharePage({
    required String address,
    required String sessionId,
    required int fromStep,
    int page = 0,
    int limit = kSharePageSize,
  });

  void requestSync();
}
