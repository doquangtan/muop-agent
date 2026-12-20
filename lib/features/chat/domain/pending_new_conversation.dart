/// Lượt gửi vào một conversation CHƯA có id (tạo mới). Khi máy chủ bắt đầu lượt, stream đầu tiên có
/// id phải được gắn đúng với lượt này, không phải với bất kỳ conversation khác đang chạy.
class PendingNewConversation {
  const PendingNewConversation({
    required this.prompt,
    required this.baselineIds,
  });

  /// Nội dung prompt vừa gửi (rỗng khi chỉ gửi ảnh)
  final String prompt;

  /// Các conversation đã có lúc gửi. Stream của chúng không thuộc lượt này.
  final Set<String> baselineIds;
}

/// Stream [conversationId] có phải của lượt đang chờ [pending] không.
///
/// - Conversation đã có lúc gửi: không phải (không bao giờ nhận nhầm stream của conversation khác).
/// - Có prompt: [streamPrompt] phải chứa prompt đã gửi. Máy chủ có thể thêm ngữ cảnh (đính kèm, đường dẫn)
///   vào prompt của lượt, nên so bằng "chứa" thay vì bằng nhau.
/// - Chỉ có ảnh (không có chữ): không có gì để so, dựa vào việc conversation là mới.
bool matchesPendingNewConversation({
  required PendingNewConversation pending,
  required String conversationId,
  required String streamPrompt,
  required bool isRunning,
}) {
  if (!isRunning || conversationId.isEmpty) return false;
  if (pending.baselineIds.contains(conversationId)) return false;
  final text = pending.prompt.trim();
  if (text.isEmpty) return true;
  return streamPrompt.contains(text);
}
