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

  test('bước rỗng của nguồn khác vẫn giữ mục dự phòng', () {
    final actions = buildTurnActions([_step(index: 5)]);
    expect(actions, hasLength(1));
    expect(actions.single.kind, TurnActionKind.other);
    expect(actions.single.step.vietnameseTitle, 'Bước 5');
  });

  test('Claude chỉ bỏ khối rỗng đã hoàn tất, giữ chữ, tool và lỗi', () {
    final empty = _step(index: 1211, thinking: '  ', content: '\n').copyWith(
      provider: 'claude-cli',
      model: 'claude-sonnet-5-5',
      inputTokens: 4,
      outputTokens: 300,
    );
    expect(buildTurnActions([empty]), isEmpty);
    expect(buildTurnActions([empty.copyWith(provider: '')]), isEmpty);
    final actions = buildTurnActions([
      empty.copyWith(thinking: 'Đọc tệp'),
      empty.copyWith(content: 'Đã xong'),
      empty.copyWith(toolCalls: [_tool]),
      empty.copyWith(status: 'ERROR'),
    ]);
    expect(actions.map((a) => a.kind), [
      TurnActionKind.thinking,
      TurnActionKind.text,
      TurnActionKind.tool,
      TurnActionKind.other,
    ]);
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

  group('kết quả agy', () {
    const header =
        'Created At: 2026-12-22T21:34:19+07:00\n'
        'Completed At: 2026-12-22T21:34:20+07:00\n';
    const body = 'Nhật ký\nCreated At: 09:00\nDuration: 1m';

    test('bản cũ bỏ tiêu đề lặp, giữ log lồng và nội dung planner', () {
      final actions = buildTurnActions([
        _step(index: 111, toolCalls: [_tool]),
        _step(
          index: 112,
          type: 'GENERIC',
          content: '$header${header}Duration: 1s\n$body',
        ),
        _step(index: 113, content: '$header$body'),
        _step(index: 114, type: 'GENERIC', content: 'Created At: x\n$body'),
      ]);
      expect(actions, hasLength(3));
      expect(actions.first.kind, TurnActionKind.tool);
      expect(actions.first.resultStep?.content, body);
      expect(actions.first.resultStep?.agyDuration, '1s');
      expect(actions[1].step.content, '$header$body');
      expect(actions[2].step.content, 'Created At: x\n$body');
    });

    test('bước chỉ có thời gian vẫn xem được', () {
      final actions = buildTurnActions([
        _step(index: 2, toolCalls: [_tool]),
        _step(index: 3, type: 'GENERIC', content: header),
      ]);
      expect(actions.single.kind, TurnActionKind.tool);
      expect(actions.single.resultStep?.content, isEmpty);
      expect(actions.single.resultStep?.agyDuration, '1s');
    });

    ToolCallInfo call(String id) =>
        ToolCallInfo.fromJson({..._tool.toJson(), 'toolUseId': id});
    AgentStep output(String id, int index) {
      final step = _step(
        index: index,
        type: 'GENERIC',
        content: '$header$body',
      );
      return AgentStep.fromJson(
        step
            .copyWith(
              agyResult: AgyToolResult(
                toolUseId: id,
                completedAt: step.createdAt.add(const Duration(seconds: 3)),
              ),
            )
            .toJson(),
      );
    }

    test('hai tool cùng bước và kết quả ngược thứ tự, ghép theo id sau khi lưu JSON', () {
      final planner = _step(index: 1, toolCalls: [call('a'), call('b')]);
      final actions = buildTurnActions([
        AgentStep.fromJson(planner.toJson()),
        output('b', 3),
        output('a', 2),
      ]);
      expect(actions, hasLength(2));
      expect(actions.map((a) => a.resultStep?.stepIndex), [2, 3]);
      expect(actions.last.toolCall?.toolUseId, 'b');
      expect(actions.last.resultStep?.content, '$header$body');
      expect(actions.first.resultStep?.agyDuration, '3s');
    });

    test('không hiện kết quả lẻ khi thiếu lệnh hoặc trùng liên kết', () {
      for (final steps in [
        [output('a', 2)],
        [
          _step(index: 1, toolCalls: [call('a'), call('a')]),
          output('a', 2),
        ],
        [
          _step(index: 1, toolCalls: [call('a')]),
          output('a', 2),
          output('a', 3),
        ],
      ]) {
        final actions = buildTurnActions(steps);
        expect(actions.every((a) => a.resultStep == null), isTrue);
        expect(actions.length, steps.expand((s) => s.toolCalls).length);
      }
    });

    test('tải thêm bước gọi sẽ khôi phục kết quả trong chi tiết', () {
      final result = output('a', 2);
      expect(buildTurnActions([result]), isEmpty);
      final actions = buildTurnActions([
        _step(index: 1, toolCalls: [call('a')]),
        result,
      ]);
      expect(actions.single.step.stepIndex, 1);
      expect(actions.single.resultStep, same(result));
    });

    test('shortParentDir rút gọn thư mục cha', () {
      expect(shortParentDir('/a/b/lib/x/y.dart'), '…/b/lib/x');
      expect(shortParentDir('/a/b/y.dart'), '/a/b');
      expect(shortParentDir('y.dart'), '/');
    });
  });
}
