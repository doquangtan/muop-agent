import 'dart:async';

import 'package:muop_agent/core/network/server_action.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_share.dart';

/// Interface (domain) của feature sessions. Presentation chỉ phụ thuộc interface này.
abstract class SessionRepository {
  Stream<List<ConversationSession>> get sessionsListStream;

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

  /// Xóa (ẩn) conversation khỏi muop. Chỉ thành công khi máy chủ xác nhận.
  Future<ServerActionResult> deleteConversation({
    required String address,
    required String conversationId,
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
