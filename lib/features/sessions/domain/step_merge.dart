import 'session_entities.dart';

/// Khóa định danh ổn định của một bước trong danh sách hội thoại.
///
/// Ưu tiên `stepId` do server cấp (giữ nguyên khi nội dung, trạng thái hoặc `toolCalls` của bước đổi).
/// Với dữ liệu cũ chưa có `stepId`, dùng tổ hợp `(stepIndex, type, createdAt, source)` để tránh trùng khi
/// agy lặp hoặc lùi `stepIndex` (xem AGENTS.md mục 8.15).
String stepKey(AgentStep step) {
  if (step.stepId.isNotEmpty) return step.stepId;
  return '${step.stepIndex}|${step.type}|${step.createdAt.toUtc().toIso8601String()}|${step.source}';
}

/// Gộp các bước mới hoặc cập nhật (`incoming`) vào danh sách đã có (`existing`).
///
/// - Bước đã có (cùng [stepKey]) được **cập nhật tại chỗ ở mọi vị trí** (đầu, giữa hoặc cuối),
///   không chỉ bước cuối (vd. kết quả tool đến muộn cập nhật bước ở giữa).
/// - Bước mới được chèn theo thời gian (`createdAt`): đặt sau mọi bước có `createdAt` không muộn hơn nó,
///   giữ nguyên thứ tự phát của server khi các bước cùng thời điểm.
/// - Không sắp lại theo `stepIndex`, vì chỉ số có thể trùng hoặc lùi giữa các thành viên chuỗi.
List<AgentStep> mergeNewerSteps(
  List<AgentStep> existing,
  List<AgentStep> incoming,
) {
  if (incoming.isEmpty) return existing;
  final result = List<AgentStep>.from(existing);
  final indexByKey = <String, int>{
    for (var i = 0; i < result.length; i++) stepKey(result[i]): i,
  };
  for (final step in incoming) {
    final key = stepKey(step);
    final existingIdx = indexByKey[key];
    if (existingIdx != null) {
      result[existingIdx] = step;
      continue;
    }
    final insertAt = _chronologicalIndex(result, step);
    result.insert(insertAt, step);
    if (insertAt == result.length - 1) {
      indexByKey[key] = insertAt;
    } else {
      for (var i = insertAt; i < result.length; i++) {
        indexByKey[stepKey(result[i])] = i;
      }
    }
  }
  return result;
}

/// Áp dụng một delta đồng bộ (`removedStepIds` + `upserts`) lên danh sách bước hiện có.
///
/// - Xóa tường minh mọi bước có `stepId` hoặc [stepKey] nằm trong [removedStepIds].
/// - Gộp [upserts] theo [stepKey]: sửa tại chỗ nếu đã có, chèn theo thời gian nếu là bước mới.
/// - Giữ nguyên mọi bước lịch sử cũ đã tải không bị nhắc tới trong delta.
List<AgentStep> applyStepDelta(
  List<AgentStep> existing, {
  List<AgentStep> upserts = const [],
  Iterable<String> removedStepIds = const [],
}) {
  final removed = <String>{
    for (final id in removedStepIds)
      if (id.isNotEmpty) id,
  };
  if (removed.isEmpty && upserts.isEmpty) return existing;

  final base = removed.isEmpty
      ? existing
      : [
          for (final step in existing)
            if (!_matchesRemoved(step, removed)) step,
        ];
  if (upserts.isEmpty) return base;
  return mergeNewerSteps(base, upserts);
}

bool _matchesRemoved(AgentStep step, Set<String> removed) {
  if (step.stepId.isNotEmpty && removed.contains(step.stepId)) return true;
  return removed.contains(stepKey(step));
}

/// Vị trí chèn `step` vào `list` (đã theo thời gian): sau mọi bước không muộn hơn nó.
int _chronologicalIndex(List<AgentStep> list, AgentStep step) {
  var i = list.length;
  while (i > 0 && list[i - 1].createdAt.isAfter(step.createdAt)) {
    i--;
  }
  return i;
}

/// Chèn một trang bước cũ (phân trang, theo thứ tự transcript) lên đầu danh sách.
///
/// - Bỏ qua bước đã có trong [existing] (trang cũ về muộn không được ghi đè phiên bản mới hơn).
/// - Bỏ qua bước nằm trong [removedStepIds] (trang cũ về muộn không được khôi phục bước đã xóa).
/// - Trả về đúng [existing] (cùng tham chiếu) khi trang không thêm bước nào.
List<AgentStep> prependOlderSteps(
  List<AgentStep> existing,
  List<AgentStep> page, {
  Set<String> removedStepIds = const {},
}) {
  if (page.isEmpty) return existing;
  final existingKeys = <String>{for (final s in existing) stepKey(s)};
  final seenInPage = <String>{};
  final older = <AgentStep>[];
  for (final step in page) {
    final key = stepKey(step);
    if (existingKeys.contains(key)) continue;
    if (removedStepIds.isNotEmpty && _matchesRemoved(step, removedStepIds)) {
      continue;
    }
    if (!seenInPage.add(key)) continue;
    older.add(step);
  }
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
