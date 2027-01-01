/// Quy tắc bàn giao khi người dùng chọn model của provider khác với conversation đang mở.
///
/// Lượt đó không đi thẳng tới conversation hiện tại mà qua `POST /api/chat/handoff`: server tạo (hoặc
/// tiếp tục) conversation của provider đích kèm ngữ cảnh của conversation nguồn.

library;

/// Provider (`claude-cli`, `codex`, `opencode` hoặc `agy`) của một id model
String providerOfModel(String id) {
  final raw = id.trim();
  if (raw.startsWith('opencode:')) return 'opencode';
  if (raw.startsWith('codex:')) return 'codex';
  if (raw.startsWith('claude-cli:') ||
      raw == 'sonnet' ||
      raw == 'opus' ||
      raw == 'haiku') {
    return 'claude-cli';
  }
  return 'agy';
}

/// Lượt có phải bàn giao sang provider khác không: model khác provider của conversation đang mở.
/// Conversation mới (chưa có id hoặc chưa biết provider) không bàn giao.
bool needsHandoff({
  required String model,
  required String conversationId,
  required String conversationSource,
  String conversationAgyAccountId = '',
  String? targetAgyAccountId,
}) {
  if (conversationId.isEmpty || conversationSource.isEmpty) return false;
  final provider = providerOfModel(model);
  if (provider != conversationSource) return true;
  // Cùng là agy nhưng khác tài khoản (chính ↔ sandbox, sandbox ↔ sandbox): dữ liệu hội thoại nằm riêng
  // theo tài khoản nên lượt đi qua bàn giao. `targetAgyAccountId` null là chưa chọn gì (giữ tài khoản cũ).
  if (provider == 'agy' && targetAgyAccountId != null) {
    return targetAgyAccountId.trim() != conversationAgyAccountId.trim();
  }
  return false;
}
