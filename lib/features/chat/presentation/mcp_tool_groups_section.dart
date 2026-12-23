import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/features/chat/domain/mcp_tool_groups.dart';
import 'package:muop_agent/features/projects/domain/project_entities.dart';

/// Danh sách tool MCP trong bảng `/` của khung chat, gom theo máy chủ.
///
/// Mỗi máy chủ là một mục thu gọn (ví dụ `muop-agent · 38 công cụ`); bấm mới thấy tool.
/// Khi đang tìm kiếm ([searching]) thì mở sẵn các nhóm để thấy kết quả ngay.
class McpToolGroupsSection extends StatelessWidget {
  const McpToolGroupsSection({
    super.key,
    required this.items,
    required this.onSelect,
    this.searching = false,
  });

  final List<CustomAgentSpec> items;
  final bool searching;
  final ValueChanged<CustomAgentSpec> onSelect;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final color = colorScheme.primary;
    final groups = groupMcpTools<CustomAgentSpec>(items, (s) => s.name);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 6, bottom: 6),
          child: Row(
            children: [
              Icon(Icons.hub_rounded, size: 14, color: color),
              const SizedBox(width: 6),
              Text(
                'Công cụ MCP',
                style: textTheme.labelSmall?.copyWith(
                  fontWeight: FontWeight.w800,
                  color: color,
                ),
              ),
            ],
          ),
        ),
        for (final group in groups)
          Container(
            key: ValueKey('mcp-group-${group.server}'),
            margin: const EdgeInsets.only(bottom: 6),
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: colorScheme.outlineVariant.withAlpha(60),
              ),
            ),
            child: ExpansionTile(
              key: ValueKey('mcp-server-${group.server}-$searching'),
              initiallyExpanded: searching,
              shape: const Border(),
              collapsedShape: const Border(),
              tilePadding: const EdgeInsets.symmetric(horizontal: 12),
              childrenPadding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
              leading: Icon(Icons.dns_rounded, size: 18, color: color),
              title: Text(
                group.server,
                style: textTheme.labelLarge?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              subtitle: Text(
                '${group.items.length} công cụ',
                style: textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  fontSize: 11,
                ),
              ),
              children: [
                for (final spec in group.items)
                  _McpToolTile(
                    spec: spec,
                    color: color,
                    onTap: () => onSelect(spec),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

class _McpToolTile extends StatelessWidget {
  const _McpToolTile({
    required this.spec,
    required this.color,
    required this.onTap,
  });

  final CustomAgentSpec spec;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return InkWell(
      key: ValueKey('mcp-tool-${spec.name}'),
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Container(
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: colorScheme.surface,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          children: [
            Icon(Icons.extension_rounded, size: 16, color: color),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    mcpToolOf(spec.name),
                    style: textTheme.labelLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: color,
                    ),
                  ),
                  if (spec.description.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      spec.description,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                        fontSize: 11,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 6),
            Icon(
              Icons.add_rounded,
              size: 16,
              color: colorScheme.onSurfaceVariant.withAlpha(140),
            ),
          ],
        ),
      ),
    );
  }
}
