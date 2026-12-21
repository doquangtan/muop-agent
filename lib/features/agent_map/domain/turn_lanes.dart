import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Khoảng của một lượt trả lời: các bước của agent trong lượt và khoảng thời gian của chúng.
class TurnSpan {
  const TurnSpan({
    required this.stepIndices,
    this.start,
    this.end,
    this.provider,
  });

  /// Chỉ số bước của các bước agent trong lượt (dùng khi lane không có thời điểm)
  final Set<int> stepIndices;

  /// Từ tin người dùng mở lượt (hoặc bước agent sớm nhất) tới bước agent muộn nhất của lượt
  final DateTime? start;
  final DateTime? end;

  /// Provider của lượt trả lời (`claude` | `agy`), lấy từ model của bước agent. `null` = không xác định.
  final String? provider;
}

/// Khoảng của một lượt từ các bước của nó. Hàm thuần.
TurnSpan turnSpan({
  required Iterable<AgentStep> agentSteps,
  AgentStep? userStep,
}) {
  final steps = agentSteps.toList();
  DateTime? first;
  DateTime? last;
  String? provider;
  for (final step in steps) {
    if (first == null || step.createdAt.isBefore(first)) first = step.createdAt;
    if (last == null || step.createdAt.isAfter(last)) last = step.createdAt;
    if (step.model.isNotEmpty) provider = providerOfModel(step.model);
  }
  return TurnSpan(
    stepIndices: {for (final step in steps) step.stepIndex},
    start: userStep?.createdAt ?? first,
    end: last,
    provider: provider,
  );
}

/// Provider từ id model: `claude-*` là Claude, còn lại là agy (model Gemini)
String providerOfModel(String model) {
  final lower = model.toLowerCase();
  return lower.contains('claude') ? 'claude' : 'agy';
}

/// Provider của nguồn thành viên (`claude-cli` → `claude`, `agy` → `agy`)
String? providerOfSource(String source) {
  if (source.isEmpty) return null;
  return source.startsWith('claude') ? 'claude' : 'agy';
}

/// Các sub-agent được gọi trong một lượt. Lane là lần gọi thật ([SubagentLane.spawned]), không phải
/// Coordinator. Lần gọi nằm trong khoảng thời gian của lượt (nếu lane có thời điểm), còn lại theo
/// bước gọi. Agent cháu đi kèm sub đã gọi nó, vì nó chạy trong vòng đời của sub đó.
List<SubagentLane> lanesForTurn(List<SubagentLane> lanes, TurnSpan span) {
  final included = <String>{};
  final result = <SubagentLane>[];
  for (final lane in lanes) {
    if (!lane.spawned || lane.id == 'Coordinator') continue;
    if (!_sameProvider(lane, span)) continue;
    if (_callInTurn(lane, span)) {
      included.add(lane.id);
      result.add(lane);
    }
  }
  // Cháu của lane đã chọn: lặp tới khi không thêm được lane nào
  var grew = true;
  while (grew) {
    grew = false;
    for (final lane in lanes) {
      if (!lane.spawned || lane.id == 'Coordinator') continue;
      if (included.contains(lane.id) || !included.contains(lane.parentId)) {
        continue;
      }
      included.add(lane.id);
      result.add(lane);
      grew = true;
    }
  }
  return result;
}

/// Lane của thành viên cùng provider với lượt. Lượt hoặc lane không rõ provider thì không lọc.
bool _sameProvider(SubagentLane lane, TurnSpan span) {
  final turn = span.provider;
  final member = providerOfSource(lane.memberSource);
  if (turn == null || member == null) return true;
  return turn == member;
}

bool _callInTurn(SubagentLane lane, TurnSpan span) {
  final at = lane.spawnedAt;
  final start = span.start;
  final end = span.end;
  if (at != null && start != null && end != null) {
    return !at.isBefore(start) && !at.isAfter(end);
  }
  return span.stepIndices.contains(lane.spawnStepIndex);
}
