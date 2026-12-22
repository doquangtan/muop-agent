import '../../sessions/domain/session_entities.dart';

/// Loại mục trong danh sách actions của một lượt AI.
enum TurnActionKind { thinking, text, tool, system, other }

/// Một mục trong danh sách actions: một phần tương tác của model, thuộc bước [step].
/// Mỗi tool call là một mục riêng; [toolCall] chỉ có với [TurnActionKind.tool].
class TurnAction {
  const TurnAction({required this.kind, required this.step, this.toolCall});

  final TurnActionKind kind;
  final AgentStep step;
  final ToolCallInfo? toolCall;
}

/// Mọi tương tác của model trong một lượt AI, theo thứ tự xuất hiện. Không lọc theo loại bước:
/// suy nghĩ, nội dung, từng tool call và thông báo hệ thống (ví dụ tác vụ nền xong) đều vào danh sách.
/// Bước không có gì để hiện vẫn có một mục [TurnActionKind.other] để không bị mất.
List<TurnAction> buildTurnActions(Iterable<AgentStep> steps) {
  final actions = <TurnAction>[];
  for (final step in steps) {
    final before = actions.length;
    if (step.thinking.trim().isNotEmpty) {
      actions.add(TurnAction(kind: TurnActionKind.thinking, step: step));
    }
    final isSystem = step.type == 'SYSTEM_MESSAGE' || step.type == 'PM_EVENT';
    // Mục text dùng nội dung đã bỏ dòng metadata; bước chỉ có metadata thì không tạo mục text trống
    if (isSystem
        ? step.content.trim().isNotEmpty
        : actionPreviewText(step.content).isNotEmpty) {
      actions.add(
        TurnAction(
          kind: isSystem ? TurnActionKind.system : TurnActionKind.text,
          step: step,
        ),
      );
    }
    for (final call in step.toolCalls) {
      actions.add(
        TurnAction(kind: TurnActionKind.tool, step: step, toolCall: call),
      );
    }
    if (actions.length == before) {
      actions.add(TurnAction(kind: TurnActionKind.other, step: step));
    }
  }
  return actions;
}

/// Dòng metadata agy đứng đầu kết quả tool (`Created At:`, `Completed At:`, `Duration:`). Không phải
/// nội dung cần đọc trong dialog nên bỏ khi xem trước; thời gian của lượt hiện ở nhãn phản hồi.
final _agyMetaLine = RegExp(r'^(Created At|Completed At|Duration):');

/// Nội dung xem trước của một mục text trong dialog actions: bỏ dòng metadata agy, giữ phần còn lại.
String actionPreviewText(String content) {
  return content
      .split('\n')
      .where((line) => !_agyMetaLine.hasMatch(line.trimLeft()))
      .join('\n')
      .trim();
}

/// Thư mục cha của một đường dẫn, rút gọn còn tối đa [maxSegments] đoạn cuối (ví dụ `…/lib/features/x`).
String shortParentDir(String path, {int maxSegments = 3}) {
  final parts = path.split('/').where((p) => p.isNotEmpty).toList();
  if (parts.length <= 1) return '/';
  final dirs = parts.sublist(0, parts.length - 1);
  if (dirs.length <= maxSegments) return '/${dirs.join('/')}';
  return '…/${dirs.sublist(dirs.length - maxSegments).join('/')}';
}

/// Nhãn chip/tiêu đề: "1 action", "3 actions".
String turnActionsLabel(int count) =>
    '$count ${count == 1 ? 'action' : 'actions'}';
