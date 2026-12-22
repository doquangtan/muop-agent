import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/chat/domain/turn_actions.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

AgentStep _step({
  required int index,
  String type = 'PLANNER_RESPONSE',
  String content = '',
  String thinking = '',
  List<ToolCallInfo> toolCalls = const [],
}) {
  return AgentStep(
    stepIndex: index,
    source: 'MODEL',
    type: type,
    status: 'DONE',
    createdAt: DateTime(2026, 12, 20, 10, 0, index),
    content: content,
    thinking: thinking,
    toolCalls: toolCalls,
    inputTokens: 0,
    outputTokens: 0,
    cacheReadTokens: 0,
    agentName: 'Coordinator',
    phase: AgentWorkflowPhase.contractDiscovery,
    vietnameseTitle: 'Bước $index',
    vietnameseDetail: '',
  );
}

const _tool = ToolCallInfo(
  name: 'read_file',
  args: {'Path': 'lib/main.dart'},
  summaryLabel: 'main.dart',
  targetPath: 'lib/main.dart',
  repoTag: '',
);

void main() {
  test('giữ mọi tương tác của model, không lọc theo loại bước', () {
    final actions = buildTurnActions([
      _step(index: 1, thinking: 'Cần đọc file trước'),
      _step(index: 2, content: 'Tôi sẽ kiểm tra mã nguồn', toolCalls: [_tool]),
      _step(
        index: 3,
        type: 'SYSTEM_MESSAGE',
        content: 'Tác vụ nền hoàn tất: Build A xong',
      ),
      _step(index: 4, content: 'Kết luận cuối cùng'),
    ]);

    expect(actions.map((a) => a.kind).toList(), [
      TurnActionKind.thinking,
      TurnActionKind.text,
      TurnActionKind.tool,
      TurnActionKind.system,
      TurnActionKind.text,
    ]);
    expect(actions[2].toolCall?.name, 'read_file');
    expect(actions[3].step.stepIndex, 3);
    expect(actions[3].step.content, 'Tác vụ nền hoàn tất: Build A xong');
  });

  test('bước rỗng vẫn có một mục để không bị mất', () {
    final actions = buildTurnActions([_step(index: 5)]);
    expect(actions, hasLength(1));
    expect(actions.single.kind, TurnActionKind.other);
    expect(actions.single.step.vietnameseTitle, 'Bước 5');
  });

  test('mỗi tool call là một mục riêng', () {
    final actions = buildTurnActions([
      _step(index: 1, toolCalls: [_tool, _tool]),
    ]);
    expect(actions.where((a) => a.kind == TurnActionKind.tool), hasLength(2));
  });

  test('nhãn đếm dùng số ít và số nhiều', () {
    expect(turnActionsLabel(0), '0 actions');
    expect(turnActionsLabel(1), '1 action');
    expect(turnActionsLabel(3), '3 actions');
  });

  group('xem trước kết quả agy', () {
    test('bỏ dòng Created At / Completed At / Duration, giữ nội dung', () {
      expect(
        actionPreviewText(
          'Created At: 2026-12-22T21:34:19+07:00\nCompleted At: 2026-12-22T21:34:20+07:00\nCreated file.',
        ),
        'Created file.',
      );
      expect(
        actionPreviewText('Created At: x\nDuration: 1m44s\nA1: Vàng'),
        'A1: Vàng',
      );
    });

    test('bước chỉ có metadata không tạo mục text trống', () {
      final actions = buildTurnActions([
        _step(
          index: 3,
          type: 'GENERIC',
          content: 'Created At: 2026-12-22T21:44:00+07:00\nCompleted At: 2026-12-22T21:45:03+07:00',
        ),
      ]);
      expect(actions, hasLength(1));
      expect(actions.single.kind, TurnActionKind.other);
    });

    test('shortParentDir rút gọn thư mục cha', () {
      expect(shortParentDir('/a/b/lib/x/y.dart'), '…/b/lib/x');
      expect(shortParentDir('/a/b/y.dart'), '/a/b');
      expect(shortParentDir('y.dart'), '/');
    });
  });
}
