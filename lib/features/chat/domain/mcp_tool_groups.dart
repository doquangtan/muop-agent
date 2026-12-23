/// Gom tool MCP theo máy chủ dựa trên tên `mcp__<server>__<tool>`.
///
/// Tên không đúng mẫu được xếp vào nhóm `khác` để không bị mất khỏi danh sách.
class McpToolGroup<T> {
  const McpToolGroup({required this.server, required this.items});

  final String server;
  final List<T> items;
}

/// Tên máy chủ trong tên tool MCP (`mcp__muop-agent__verify_start` → `muop-agent`).
String mcpServerOf(String name) {
  final parts = name.split('__');
  return parts.length >= 3 && parts.first == 'mcp' && parts[1].isNotEmpty
      ? parts[1]
      : 'khác';
}

/// Tên tool ngắn trong tên đầy đủ (`mcp__muop-agent__verify_start` → `verify_start`).
String mcpToolOf(String name) {
  final parts = name.split('__');
  return parts.length >= 3 ? parts.sublist(2).join('__') : name;
}

/// Gom danh sách theo máy chủ, giữ thứ tự xuất hiện của máy chủ và của tool trong từng nhóm.
List<McpToolGroup<T>> groupMcpTools<T>(
  List<T> items,
  String Function(T item) nameOf,
) {
  final order = <String>[];
  final byServer = <String, List<T>>{};
  for (final item in items) {
    final server = mcpServerOf(nameOf(item));
    if (!byServer.containsKey(server)) {
      order.add(server);
      byServer[server] = <T>[];
    }
    byServer[server]!.add(item);
  }
  return [
    for (final server in order)
      McpToolGroup<T>(server: server, items: byServer[server]!),
  ];
}
