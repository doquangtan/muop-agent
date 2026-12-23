import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/chat/domain/mcp_tool_groups.dart';

void main() {
  test('tách máy chủ và tên tool từ mcp__<server>__<tool>', () {
    expect(mcpServerOf('mcp__muop-agent__verify_start'), 'muop-agent');
    expect(mcpToolOf('mcp__muop-agent__verify_start'), 'verify_start');
    expect(mcpServerOf('mcp__github__create__issue'), 'github');
    expect(mcpToolOf('mcp__github__create__issue'), 'create__issue');
  });

  test('tên không đúng mẫu vào nhóm khác và giữ nguyên tên', () {
    expect(mcpServerOf('plain-command'), 'khác');
    expect(mcpToolOf('plain-command'), 'plain-command');
    expect(mcpServerOf('mcp____tool'), 'khác');
  });

  test('gom theo máy chủ, giữ thứ tự xuất hiện', () {
    final groups = groupMcpTools<String>([
      'mcp__muop-agent__desk_apps',
      'mcp__github__list',
      'mcp__muop-agent__screen_status',
      'loose',
    ], (s) => s);
    expect(groups.map((g) => g.server).toList(), [
      'muop-agent',
      'github',
      'khác',
    ]);
    expect(groups[0].items, [
      'mcp__muop-agent__desk_apps',
      'mcp__muop-agent__screen_status',
    ]);
    expect(groups[1].items, ['mcp__github__list']);
  });

  test('danh sách rỗng cho kết quả rỗng', () {
    expect(groupMcpTools<String>(const [], (s) => s), isEmpty);
  });
}
