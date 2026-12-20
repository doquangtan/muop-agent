import 'session_entities.dart';

/// Khóa định danh của một bước trong danh sách hội thoại.
///
/// Không dùng riêng `stepIndex`: agy đôi khi ghi bước mới với chỉ số đã dùng hoặc lùi lại (ví dụ tin người dùng
/// và phản hồi của lượt sau trùng chỉ số với lượt trước, xem AGENTS.md mục 8.15). Loại bước, thời điểm tạo và
/// nguồn đủ để phân biệt các bước đó. Không đưa nội dung vào khóa: bước đang chạy có thể đổi nội dung/trạng thái
/// và phải được cập nhật tại chỗ, không coi là bước mới.
String stepKey(AgentStep step) =>
    '${step.stepIndex}|${step.type}|${step.createdAt.toUtc().toIso8601String()}|${step.source}';

/// Gộp snapshot mới (`incoming`) vào danh sách đã có (`existing`).
///
/// - Bước đã có (cùng khóa) giữ nguyên vị trí; nếu đang là bước cuối thì được cập nhật nội dung/trạng thái.
/// - Bước mới được chèn theo THỜI GIAN: đặt sau mọi bước có `createdAt` không muộn hơn nó. Thường đó là cuối
///   danh sách (bước mới nhất). Khác khi chuỗi conversation (xem `chat/thread.rs`) đưa về bước cũ của một
///   thành viên mà client chưa có: nối vào cuối sẽ làm bước cũ hiện như vừa xảy ra.
/// - Không sắp lại theo `stepIndex`, vì chỉ số có thể trùng hoặc lùi; giữ thứ tự của danh sách đã có.
List<AgentStep> mergeNewerSteps(
  List<AgentStep> existing,
  List<AgentStep> incoming,
) {
  if (incoming.isEmpty) return existing;
  if (existing.isEmpty) return incoming;
  final result = List<AgentStep>.from(existing);
  final keys = <String>{for (final s in result) stepKey(s)};
  for (final step in incoming) {
    final key = stepKey(step);
    if (keys.contains(key)) {
      if (stepKey(result.last) == key) result[result.length - 1] = step;
      continue;
    }
    keys.add(key);
    result.insert(_chronologicalIndex(result, step), step);
  }
  return result;
}

/// Vị trí chèn `step` vào `list` (đã theo thời gian): sau mọi bước không muộn hơn nó.
int _chronologicalIndex(List<AgentStep> list, AgentStep step) {
  var i = list.length;
  while (i > 0 && list[i - 1].createdAt.isAfter(step.createdAt)) {
    i--;
  }
  return i;
}

/// Chèn một trang bước cũ (phân trang, theo thứ tự transcript) lên đầu danh sách, bỏ các bước đã có.
/// Trả về đúng `existing` (cùng số phần tử) khi trang không có bước mới.
List<AgentStep> prependOlderSteps(
  List<AgentStep> existing,
  List<AgentStep> page,
) {
  final keys = existing.map(stepKey).toSet();
  final older = page.where((s) => !keys.contains(stepKey(s))).toList();
  if (older.isEmpty) return existing;
  return [...older, ...existing];
}

/// Giữ các bước cũ đã nạp bằng phân trang khi nhận snapshot mới hơn (snapshot chỉ chứa các bước cuối).
List<AgentStep> preserveOlderSteps(
  List<AgentStep> existing,
  List<AgentStep> incoming,
) {
  if (incoming.isEmpty) return existing;
  if (existing.isEmpty) return incoming;
  final incomingKeys = incoming.map(stepKey).toSet();
  final firstMissing = !incomingKeys.contains(stepKey(existing.first));
  if (firstMissing || existing.length > incoming.length) {
    return mergeNewerSteps(existing, incoming);
  }
  return incoming;
}
