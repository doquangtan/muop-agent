import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Khoảng của một lượt trả lời: các bước của agent trong lượt và khoảng thời gian của chúng.
class TurnSpan {
  const TurnSpan({
    required this.stepIndices,
    this.start,
    this.end,
    this.provider,
    this.nextStart,
  });

  /// Chỉ số bước của các bước agent trong lượt (dùng khi lane không có thời điểm)
  final Set<int> stepIndices;

  /// Từ tin người dùng mở lượt (hoặc bước agent sớm nhất) tới bước agent muộn nhất của lượt
  final DateTime? start;
  final DateTime? end;

  /// Provider của lượt trả lời (`claude` | `codex` | `opencode` | `agy`), lấy từ model của bước agent. `null` = không xác định.
  final String? provider;

  /// Mốc bắt đầu của lượt kế tiếp (tin người dùng kế tiếp). `null` = đây là lượt cuối.
  final DateTime? nextStart;
}

/// Khoảng của một lượt từ các bước của nó. Hàm thuần.
TurnSpan turnSpan({
  required Iterable<AgentStep> agentSteps,
  AgentStep? userStep,
  DateTime? nextStart,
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
    nextStart: nextStart,
  );
}

/// Provider từ id model: `opencode:*` là `opencode`, `codex:*` là `codex`,
/// `claude-*` là `claude`, còn lại là `agy` (model Gemini).
String providerOfModel(String model) {
  final raw = model.trim();
  if (isOpencodeModelId(raw)) return kOpencodeProvider;
  final lower = raw.toLowerCase();
  if (lower.startsWith('codex:') || lower.startsWith('codex-cli:')) {
    return 'codex';
  }
  return lower.contains('claude') ? 'claude' : 'agy';
}

/// Provider của nguồn thành viên (`claude-cli` → `claude`, `codex` → `codex`,
/// `opencode` → `opencode`, `agy` → `agy`).
String? providerOfSource(String source) {
  final lower = source.trim().toLowerCase();
  if (lower.isEmpty) return null;
  if (lower.startsWith('claude')) return 'claude';
  if (lower.startsWith('codex')) return 'codex';
  if (lower == kOpencodeProvider) return kOpencodeProvider;
  return 'agy';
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

/// Độ lệch cho phép sau bước cuối của lượt (độ phân giải giây của transcript).
const Duration kTurnEndSlack = Duration(seconds: 1);

/// Thời điểm [at] thuộc lượt: nằm trong khoảng của lượt, hoặc trong khe giữa lượt này và lượt kế tiếp.
/// Khe đó là lúc duyệt kế hoạch (Sơ đồ PM) chạy sub-agent sau khi lượt đã trả lời xong và trước khi
/// người dùng gửi lượt mới: các sub-agent và kế hoạch đó thuộc lượt đã lập kế hoạch.
bool atTimeInTurn(DateTime at, TurnSpan span) {
  final start = span.start;
  final end = span.end;
  if (start == null || end == null) return false;
  // Thời điểm của bước transcript chỉ chính xác tới giây (cắt phần lẻ) còn kế hoạch/lane có phần lẻ giây, nên
  // kế hoạch nộp trong giây cuối của lượt có thể lệch sau `end` dưới 1 giây (lượt cuối không có `nextStart`
  // để bù thì thẻ duyệt kế hoạch biến mất).
  final endWithSlack = end.add(kTurnEndSlack);
  if (!at.isBefore(start) && !at.isAfter(endWithSlack)) return true;
  final next = span.nextStart;
  return next != null && at.isAfter(end) && at.isBefore(next);
}

bool _callInTurn(SubagentLane lane, TurnSpan span) {
  final at = lane.spawnedAt;
  final start = span.start;
  final end = span.end;
  if (at != null && start != null && end != null) {
    return atTimeInTurn(at, span);
  }
  return span.stepIndices.contains(lane.spawnStepIndex);
}
