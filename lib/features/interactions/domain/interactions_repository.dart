import 'dart:async';

import 'package:muop_agent/features/interactions/domain/interaction_entities.dart';

/// Interface (domain) của feature interactions. Presentation chỉ phụ thuộc interface này.
abstract class InteractionsRepository {
  Stream<List<PendingRetry>> get retryUpdateStream;

  Future<bool> cancelRetry({
    required String address,
    required String conversationId,
  });

  /// Quyết định chờ xác nhận khi lượt bị giới hạn (auto retry tắt), mỗi lần thay đổi
  Stream<List<RetryDecision>> get retryDecisionStream;

  /// Hẹn gửi lại lượt bị giới hạn. `autoRetry` bật tự động cho các lần sau.
  Future<({bool ok, String message, PendingRetry? pending})> confirmRetryDecision({
    required String address,
    required String conversationId,
    required bool autoRetry,
  });

  /// Bỏ qua quyết định chờ xác nhận
  Future<bool> dismissRetryDecision({
    required String address,
    required String conversationId,
  });

  /// Danh sách tin nhắn đã hẹn giờ còn chờ, mỗi lần thay đổi
  Stream<List<ScheduledSend>> get scheduleUpdateStream;

  /// Kết quả khi máy chủ gửi một tin đã hẹn giờ
  Stream<ScheduleResult> get scheduleResultStream;

  /// Đặt lịch gửi `prompt` vào conversation sau `delaySeconds` giây (tính trên máy chủ).
  Future<({bool ok, String message, ScheduledSend? item})> scheduleSend({
    required String address,
    required String conversationId,
    required String projectPath,
    required String model,
    required String agentName,
    required String prompt,
    required int delaySeconds,
  });

  /// Hủy một tin đã hẹn giờ. `false` nếu lịch đã gửi hoặc đã hủy.
  Future<bool> cancelScheduledSend({
    required String address,
    required String id,
  });

  /// Gửi ngay lịch đang chờ, bỏ qua giờ hẹn (`/api/chat/retry/send-now`).
  /// `message` là lý do khi `ok` là false.
  Future<({bool ok, String message})> sendRetryNow({
    required String address,
    required String conversationId,
  });

  /// Trạng thái gửi lại của conversation lúc mở (lịch đang chờ, quyết định, tin hẹn giờ).
  /// null nếu không đọc được. Dùng để hiện lại dù app vừa khởi động hay vừa đổi conversation.
  Future<ConversationRetryState?> fetchConversationRetryState({
    required String address,
    required String conversationId,
  });

  /// Cấu hình tự gửi lại của conversation; null nếu không đọc được
  Future<ConversationRetryConfig?> fetchRetryConfig({
    required String address,
    required String conversationId,
  });

  /// Lưu cấu hình tự gửi lại. `message` là lỗi từ server khi `ok` là false.
  Future<({bool ok, String message})> saveRetryConfig({
    required String address,
    required ConversationRetryConfig config,
  });

  Future<List<PlanArtifactInfo>> fetchPendingPlans({
    required String address,
    required String conversationId,
  });

  Future<({bool ok, String message})> submitPlanAction({
    required String address,
    required String conversationId,
    required String fileName,
    required String action, // 'approve' | 'reject' | 'cancel'
    String feedback = '',
    String model = '',
  });

  Future<List<AIQuestion>> fetchAIQuestions(String conversationId);

  Future<bool> submitAIAnswer(String questionId, String answer);

  Future<PendingClaudeInteraction?> fetchPendingClaudeInteraction(
    String conversationId,
  );

  Future<String?> respondClaudeInteraction({
    required String conversationId,
    required String toolUseId,
    required String projectPath,
    required String model,
    required String decision,
    List<Map<String, String>> answers = const [],
    String feedback = '',
  });
}
