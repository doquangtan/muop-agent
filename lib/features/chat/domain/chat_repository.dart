import 'dart:async';

import 'package:muop_agent/features/chat/domain/chat_entities.dart';

/// Interface (domain) của feature chat. Presentation chỉ phụ thuộc interface này.
abstract class ChatRepository {
  Stream<ChatTurnStreamState> get chatStream;

  Future<ChatSendResult> sendRemoteChatPrompt({
    required String address,
    required String prompt,
    required String projectPath,
    String? conversationId,
    String? agentName,
    String? model,
    List<ChatImageAttachment> images = const [],
    String? clientMessageId,
  });

  /// Gửi lượt sang provider khác với conversation đang mở (agy ↔ Claude) bằng bàn giao
  /// (`POST /api/chat/handoff`). Thành công thì `conversationId` là conversation đích để chuyển sang.
  Future<ChatSendResult> sendHandoffPrompt({
    required String address,
    required String conversationId,
    required String prompt,
    required String projectPath,
    required String model,
    String? agentName,
    List<ChatImageAttachment> images = const [],
    String? clientMessageId,
  });

  /// Tra cứu trạng thái gửi tin theo `clientMessageId` qua
  /// `GET /api/chat/message-status?clientMessageId=...`.
  ///
  /// Trả về cùng kiểu [ChatSendResult] với `POST /api/chat/send`: `accepted`, `pending`,
  /// `failed` hoặc `unknown`. Lỗi mạng/timeout luôn trả `unknown` để tránh gửi lặp.
  Future<ChatSendResult> fetchMessageStatus({
    required String address,
    required String clientMessageId,
    Duration timeout = const Duration(seconds: 10),
  });

  Future<bool> stopRemoteChatTurn({
    required String address,
    required String conversationId,
  });

  /// Trả lời yêu cầu quyền dùng tool. Trả về `null` khi máy chủ nhận, hoặc thông báo lỗi.
  Future<String?> answerRemotePermission({
    required String address,
    required String conversationId,
    required String requestId,
    required bool allow,
  });

  /// Quyết định kế hoạch đang chờ duyệt (`ExitPlanMode`) qua `POST /api/chat/plan/answer`.
  /// `decision` là `approve`, `feedback` (kèm góp ý) hoặc `cancel`. Trả về `null` khi máy chủ nhận,
  /// hoặc thông báo lỗi.
  Future<String?> answerRemotePlan({
    required String address,
    required String conversationId,
    required String requestId,
    required String decision,
    String feedback = '',
  });
}
