import 'dart:convert';

import '../../delegation/domain/delegation_models.dart';
import '../../sessions/domain/session_entities.dart';
import 'turn_actions.dart';

/// Tên server MCP của muop-agent trong tool call của agy (`ServerName`) và Claude (`mcp__muop-agent__<tool>`).
const _pmMcpServer = 'muop-agent';

/// Tool MCP làm thay đổi kế hoạch hoặc task PM. Tool chỉ đọc (`delegate_status`, `delegate_plan_status`,
/// `delegate_quota`, `delegate_list_models`, `delegate_wait`) và tool nhận sự kiện (`pm_next_event`) không
/// nằm trong danh sách, nên không làm lượt hiện chip Sơ đồ phân rã.
const pmMutatingTools = <String>{
  'delegate_submit_plan',
  'delegate_start',
  'delegate_reply',
  'delegate_cancel',
  'pm_add_task',
  'pm_skip_task',
  'pm_edit_plan',
  'pm_edit_task',
  'pm_report_verification',
};

/// Tool MCP chỉ đọc hoặc nhận sự kiện nhưng vẫn "liên quan" tới kế hoạch: dùng để quyết định lượt nào mang
/// thẻ kế hoạch (xem [pmTouchOfActions] với `includeReads`). Không làm lượt hiện chip Sơ đồ phân rã.
const pmReadTools = <String>{
  'delegate_plan_status',
  'delegate_status',
  'delegate_wait',
  'pm_next_event',
};

/// Kế hoạch và task PM mà các tool PM trong một lượt đã tác động tới.
/// `delegate_start`, `delegate_reply`, `delegate_cancel` chỉ có `taskId`; `pm_*` có `planId`;
/// `pm_next_event` chỉ có `parentConversationId` (khi tính cả tool đọc).
class PmToolTouch {
  const PmToolTouch({
    this.planIds = const {},
    this.taskIds = const {},
    this.parentIds = const {},
  });

  final Set<String> planIds;
  final Set<String> taskIds;

  /// `parentConversationId` của các tool đọc/nhận sự kiện (chỉ khi `includeReads`).
  final Set<String> parentIds;

  bool get isEmpty => planIds.isEmpty && taskIds.isEmpty && parentIds.isEmpty;

  /// Kế hoạch có bị tool PM của lượt tác động không: trùng `planId`, có task trùng `taskId`, hoặc (tool đọc)
  /// cùng `parentConversationId` với kế hoạch.
  bool matches(PmPlan plan) {
    if (planIds.contains(plan.planId)) return true;
    if (parentIds.isNotEmpty &&
        (parentIds.contains(plan.parentConversationId) ||
            parentIds.contains(plan.rootConversationId))) {
      return true;
    }
    return plan.tasks.any(
      (t) => t.taskId.isNotEmpty && taskIds.contains(t.taskId),
    );
  }
}

/// Tên tool và tham số của một tool call MCP muop-agent. Trả null nếu không phải tool của server này.
({String tool, Object? args})? _muopMcpCall(ToolCallInfo call) {
  if (call.name == 'call_mcp_tool') {
    // agy: args = {ServerName, ToolName, Arguments}
    if (call.args['ServerName'] != _pmMcpServer) return null;
    final tool = call.args['ToolName'];
    if (tool is! String || tool.isEmpty) return null;
    return (tool: tool, args: call.args['Arguments']);
  }
  const prefix = 'mcp__${_pmMcpServer}__';
  if (call.name.startsWith(prefix)) {
    return (tool: call.name.substring(prefix.length), args: call.args);
  }
  return null;
}

final _agyTruncation = RegExp(r'\n<truncated \d+ bytes>$');

/// agy có thể cắt giữa một task. Chỉ giữ các trường hoàn chỉnh trước dấu
/// phẩy cuối cùng ở cấp ngoài, tránh lấy nhầm mã từ prompt hay task con.
String _completeFields(String raw) {
  var depth = 0;
  var quoted = false;
  var end = -1;
  for (var i = 0; i < raw.length; i++) {
    final c = raw[i];
    if (quoted && c == '\\') {
      i++;
    } else if (c == '"') {
      quoted = !quoted;
    } else if (!quoted) {
      if (c == '{' || c == '[') depth++;
      if (c == '}' || c == ']') depth--;
      if (depth == 1 && c == ',') end = i;
    }
  }
  return end < 0 ? '{}' : '${raw.substring(0, end)}}';
}

/// Scanner agy trả Arguments dạng chuỗi JSON, kể cả khi CLI gửi object.
Map<String, dynamic>? _pmArguments(Object? raw) {
  if (raw is String) {
    try {
      raw = jsonDecode(
        _agyTruncation.hasMatch(raw) ? _completeFields(raw) : raw,
      );
    } on FormatException {
      return null;
    }
  }
  return raw is Map ? raw.cast<String, dynamic>() : null;
}

/// Gom `planId`/`taskId` từ các tool PM làm thay đổi trạng thái trong danh sách actions của một lượt.
/// `includeReads` tính thêm tool đọc/nhận sự kiện ([pmReadTools]) để biết lượt nào "đụng tới" kế hoạch
/// (dùng cho vị trí thẻ kế hoạch, không dùng cho chip Sơ đồ phân rã).
PmToolTouch pmTouchOfActions(
  Iterable<TurnAction> actions, {
  bool includeReads = false,
}) {
  final planIds = <String>{};
  final taskIds = <String>{};
  final parentIds = <String>{};
  for (final action in actions) {
    final call = action.toolCall;
    if (call == null) continue;
    final parsed = _muopMcpCall(call);
    if (parsed == null) continue;
    final isRead = pmReadTools.contains(parsed.tool);
    if (!pmMutatingTools.contains(parsed.tool) && !(includeReads && isRead)) {
      continue;
    }
    final args = _pmArguments(parsed.args);
    if (args == null) continue;
    final planId = args['planId'];
    if (planId is String && planId.isNotEmpty) planIds.add(planId);
    final taskId = args['taskId'];
    if (taskId is String && taskId.isNotEmpty) taskIds.add(taskId);
    if (isRead) {
      final parent = args['parentConversationId'];
      if (parent is String && parent.isNotEmpty) parentIds.add(parent);
    }
  }
  return PmToolTouch(planIds: planIds, taskIds: taskIds, parentIds: parentIds);
}
