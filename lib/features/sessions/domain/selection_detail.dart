import 'session_entities.dart';

/// Conversation đang được chọn có cần tải chi tiết (steps) mà chưa có không.
///
/// Danh sách `sessions:list` chỉ có tóm tắt, không có bước. Khi app tự chọn conversation mặc định
/// (lần đầu mở app, hoặc khi conversation đang chọn bị mất), không ai bấm chọn nên không có lần tải
/// chi tiết nào, và khung chat trống. Hàm này cho biết có cần tải hay không.
bool needsDetailForSelection({
  required String? selectedId,
  required bool isNewConversationMode,
  required Iterable<ConversationSession> sessions,
  required Set<String> loadingIds,
  required Set<String> failedIds,
}) {
  if (selectedId == null || isNewConversationMode) return false;
  // Đang tải, hoặc đã thử và lỗi: không tải lại ở mỗi lần danh sách đổi
  if (loadingIds.contains(selectedId) || failedIds.contains(selectedId)) {
    return false;
  }
  for (final session in sessions) {
    if (session.id == selectedId) return session.steps.isEmpty;
  }
  return false;
}
