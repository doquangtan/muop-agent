import 'session_entities.dart';

/// Khóa định danh của một bước trong danh sách hội thoại.
///
/// Không dùng riêng `stepIndex`: agy đôi khi ghi bước mới với chỉ số đã dùng hoặc lùi lại (ví dụ tin người dùng
/// và phản hồi của lượt sau trùng chỉ số với lượt trước, xem AGENTS.md mục 8.15). Loại bước, thời điểm tạo và
/// nguồn đủ để phân biệt các bước đó. Không đưa nội dung vào khóa: bước đang chạy có thể đổi nội dung/trạng thái
/// và phải được cập nhật tại chỗ, không coi là bước mới.
String stepKey(AgentStep step) =>
    '${step.stepIndex}|${step.type}|${step.createdAt.toUtc().toIso8601String()}|${step.source}';

/// Gộp snapshot mới (`incoming`, theo đúng thứ tự trong transcript) vào danh sách đã có (`existing`).
///
/// - Bước đã có (cùng khóa) giữ nguyên vị trí; nếu đang là bước cuối thì được cập nhật nội dung/trạng thái.
/// - Bước mới nối vào cuối theo thứ tự xuất hiện.
/// - Không sắp lại theo `stepIndex`, vì chỉ số có thể trùng hoặc lùi.
List<AgentStep> mergeNewerSteps(
  List<AgentStep> existing,
  List<AgentStep> incoming,
) {
  if (incoming.isEmpty) return existing;
  if (existing.isEmpty) return incoming;
  final result = List<AgentStep>.from(existing);
  final positions = <String, int>{
    for (var i = 0; i < result.length; i++) stepKey(result[i]): i,
  };
  for (final step in incoming) {
    final key = stepKey(step);
    final pos = positions[key];
    if (pos == null) {
      positions[key] = result.length;
      result.add(step);
    } else if (pos == result.length - 1) {
      result[pos] = step;
    }
  }
  return result;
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
