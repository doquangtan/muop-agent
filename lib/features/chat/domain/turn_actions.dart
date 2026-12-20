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
    if (step.content.trim().isNotEmpty) {
      actions.add(
        TurnAction(
          kind: step.type == 'SYSTEM_MESSAGE'
              ? TurnActionKind.system
              : TurnActionKind.text,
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

/// Nhãn chip/tiêu đề: "1 action", "3 actions".
String turnActionsLabel(int count) => '$count ${count == 1 ? 'action' : 'actions'}';
