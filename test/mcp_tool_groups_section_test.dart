import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/features/chat/presentation/mcp_tool_groups_section.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';

CustomAgentSpec _tool(String name, String description) => CustomAgentSpec(
  name: name,
  description: description,
  kind: 'mcp',
  filePath: '',
  bodyContent: '',
);

final _items = [
  _tool('mcp__muop-agent__desk_apps', 'Liệt kê ứng dụng'),
  _tool('mcp__muop-agent__verify_start', 'Chạy kiểm tra'),
  _tool('mcp__github__list_issues', 'Liệt kê issue'),
];

Widget _host({
  required bool searching,
  required void Function(CustomAgentSpec) onSelect,
}) {
  return MaterialApp(
    home: Scaffold(
      body: SingleChildScrollView(
        child: McpToolGroupsSection(
          items: _items,
          searching: searching,
          onSelect: onSelect,
        ),
      ),
    ),
  );
}

void main() {
  testWidgets('gom theo máy chủ, tool ẩn cho tới khi bấm nhóm', (tester) async {
    await tester.pumpWidget(_host(searching: false, onSelect: (_) {}));

    expect(find.text('muop-agent'), findsOneWidget);
    expect(find.text('github'), findsOneWidget);
    expect(find.text('2 công cụ'), findsOneWidget);
    expect(find.text('1 công cụ'), findsOneWidget);
    expect(find.text('desk_apps'), findsNothing);
    expect(find.text('list_issues'), findsNothing);

    await tester.tap(find.text('muop-agent'));
    await tester.pumpAndSettle();

    expect(find.text('desk_apps'), findsOneWidget);
    expect(find.text('verify_start'), findsOneWidget);
    expect(find.text('list_issues'), findsNothing);
  });

  testWidgets('khi tìm kiếm thì mở sẵn các nhóm', (tester) async {
    await tester.pumpWidget(_host(searching: true, onSelect: (_) {}));
    await tester.pumpAndSettle();

    expect(find.text('desk_apps'), findsOneWidget);
    expect(find.text('list_issues'), findsOneWidget);
  });

  testWidgets('bấm một tool trả đúng tool đã chọn', (tester) async {
    CustomAgentSpec? picked;
    await tester.pumpWidget(
      _host(searching: true, onSelect: (s) => picked = s),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey('mcp-tool-mcp__muop-agent__verify_start')),
    );
    await tester.pump();

    expect(picked?.name, 'mcp__muop-agent__verify_start');
  });

  testWidgets('phát hiện chữ mô tả tool vẫn hiện trong nhóm đã mở', (
    tester,
  ) async {
    await tester.pumpWidget(_host(searching: true, onSelect: (_) {}));
    await tester.pumpAndSettle();
    expect(find.text('Chạy kiểm tra'), findsOneWidget);
  });
}
