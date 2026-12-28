part of '../chat_canvas_view.dart';

/// Danh sách actions của một lượt AI: mọi tương tác của model (suy nghĩ, nội dung, tool call,
/// thông báo hệ thống), thu gọn được
class _TurnActionsSection extends StatefulWidget {
  const _TurnActionsSection({
    required this.actions,
    required this.baseUrl,
    required this.initiallyExpanded,
    required this.onTapAction,
    required this.onDownloadFile,
  });

  final List<TurnAction> actions;
  final String baseUrl;
  final bool initiallyExpanded;
  final ValueChanged<TurnAction> onTapAction;
  final ValueChanged<String> onDownloadFile;

  @override
  State<_TurnActionsSection> createState() => _TurnActionsSectionState();
}

class _TurnActionsSectionState extends State<_TurnActionsSection> {
  late bool _expanded;

  @override
  void initState() {
    super.initState();
    _expanded = widget.initiallyExpanded;
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: () => setState(() => _expanded = !_expanded),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  _expanded
                      ? Icons.keyboard_arrow_down_rounded
                      : Icons.keyboard_arrow_right_rounded,
                  size: 18,
                  color: colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: 4),
                Icon(
                  Icons.auto_awesome_outlined,
                  size: 14,
                  color: colorScheme.primary,
                ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    turnActionsLabel(widget.actions.length),
                    style: textTheme.labelMedium?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
        if (_expanded)
          Container(
            margin: const EdgeInsets.only(left: 9, top: 4, bottom: 4),
            padding: const EdgeInsets.only(left: 12),
            decoration: BoxDecoration(
              border: Border(
                left: BorderSide(color: colorScheme.outlineVariant, width: 1.5),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final action in widget.actions)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: InkWell(
                      key: ValueKey(
                        'turn-action-${action.step.stepIndex}-'
                        '${action.kind.name}-${action.toolCall?.name ?? ''}',
                      ),
                      borderRadius: BorderRadius.circular(6),
                      onTap: () => widget.onTapAction(action),
                      child: _buildAction(
                        context,
                        action,
                        colorScheme,
                        textTheme,
                      ),
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildAction(
    BuildContext context,
    TurnAction action,
    ColorScheme colorScheme,
    TextTheme textTheme,
  ) {
    switch (action.kind) {
      case TurnActionKind.tool:
        final call = action.toolCall!;
        final row = _buildToolActionRow(context, call, colorScheme, textTheme);
        // Ảnh của chính tool call (đọc từ transcript) trước, tệp theo đường dẫn là dự phòng
        final urls = call.imageUrls.isNotEmpty
            ? call.imageUrls
            : action.step.imageUrls.isNotEmpty
            ? action.step.imageUrls
            : <String>[?_toolImageUrl(call)];
        if (urls.isEmpty) return row;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            row,
            const SizedBox(height: 6),
            ChatImageThumbs(
              urls: urls,
              baseUrl: widget.baseUrl,
              alignEnd: false,
            ),
          ],
        );
      case TurnActionKind.thinking:
        return Text(
          action.step.thinking.trim(),
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
          style: textTheme.bodySmall?.copyWith(
            color: colorScheme.onSurfaceVariant,
            fontStyle: FontStyle.italic,
            height: 1.4,
          ),
        );
      case TurnActionKind.text:
        return Text(
          action.step.content.trim(),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: textTheme.bodySmall?.copyWith(
            color: colorScheme.onSurface,
            height: 1.4,
          ),
        );
      case TurnActionKind.system:
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.hub_rounded, size: 14, color: colorScheme.tertiary),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                action.step.content.trim(),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                  height: 1.4,
                ),
              ),
            ),
          ],
        );
      case TurnActionKind.other:
        return Row(
          children: [
            Icon(
              action.step.icon,
              size: 14,
              color: colorScheme.onSurfaceVariant,
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                action.step.vietnameseTitle,
                overflow: TextOverflow.ellipsis,
                style: textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        );
    }
  }

  Widget _buildToolActionRow(
    BuildContext context,
    ToolCallInfo tc,
    ColorScheme colorScheme,
    TextTheme textTheme,
  ) {
    IconData icon = Icons.build_outlined;
    String actionVerb = tc.name;
    String targetBadge = tc.summaryLabel;

    final path = (tc.targetPath ?? '${tc.args['Path'] ?? ''}').trim();
    final basename = path.isNotEmpty ? path.split('/').last : '';

    switch (tc.name) {
      case 'call_mcp_tool':
        actionVerb = 'MCP';
        targetBadge = '${tc.args['ToolName'] ?? tc.summaryLabel}';
        break;
      case 'read_file':
      case 'view_file_outline':
        icon = Icons.description_outlined;
        actionVerb = 'Read';
        targetBadge = basename.isNotEmpty ? basename : tc.summaryLabel;
        break;
      case 'edit_file':
        icon = Icons.edit_outlined;
        actionVerb = 'Edited';
        targetBadge = basename.isNotEmpty ? basename : tc.summaryLabel;
        break;
      case 'write_file':
        icon = Icons.note_add_outlined;
        actionVerb = 'Created';
        targetBadge = basename.isNotEmpty ? basename : tc.summaryLabel;
        break;
      case 'run_command':
        icon = Icons.terminal_rounded;
        actionVerb = 'Ran command';
        final cmd = '${tc.args['CommandLine'] ?? ''}'.trim();
        targetBadge = cmd.isNotEmpty ? cmd : tc.summaryLabel;
        break;
      case 'invoke_subagent':
        icon = Icons.call_split_rounded;
        actionVerb = 'Subagent';
        targetBadge =
            '${tc.args['TypeName'] ?? tc.args['Role'] ?? tc.summaryLabel}';
        break;
      case 'grep_search':
      case 'find_by_name':
        icon = Icons.search_rounded;
        actionVerb = 'Searched';
        targetBadge = '${tc.args['Query'] ?? tc.args['Pattern'] ?? ''}';
        break;
      case 'update_steps':
      case 'TodoWrite':
        icon = Icons.checklist_rounded;
        actionVerb = 'Checklist';
        final parsed = parseSnapshotChecklist(tc);
        if (parsed != null && parsed.isNotEmpty) {
          final done = parsed.where((e) => e.isDone).length;
          targetBadge = '$done/${parsed.length} bước xong';
        } else {
          targetBadge = tc.summaryLabel;
        }
        break;
      case 'TaskCreate':
        icon = Icons.checklist_rounded;
        actionVerb = 'Task +';
        final subject = '${tc.args['subject'] ?? ''}'.trim();
        targetBadge = subject.isNotEmpty ? subject : tc.summaryLabel;
        break;
      case 'TaskUpdate':
        icon = Icons.checklist_rounded;
        actionVerb = 'Task';
        final taskId = '${tc.args['taskId'] ?? ''}'.trim();
        final status = '${tc.args['status'] ?? ''}'.trim();
        targetBadge = taskId.isNotEmpty
            ? (status.isNotEmpty ? '#$taskId → $status' : '#$taskId')
            : tc.summaryLabel;
        break;
    }

    final row = Row(
      children: [
        Icon(icon, size: 14, color: colorScheme.onSurfaceVariant),
        const SizedBox(width: 6),
        Text(
          actionVerb,
          style: textTheme.labelSmall?.copyWith(
            color: colorScheme.onSurfaceVariant,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(width: 6),
        Flexible(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(5),
            ),
            child: Text(
              targetBadge,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textTheme.labelSmall?.copyWith(
                fontFamily: 'monospace',
                fontSize: 11,
                color: colorScheme.onSurface,
              ),
            ),
          ),
        ),
        if (path.startsWith('/')) ...[
          const SizedBox(width: 6),
          Tooltip(
            message: 'Tải file $basename về máy',
            child: InkWell(
              borderRadius: BorderRadius.circular(4),
              onTap: () => widget.onDownloadFile(path),
              child: Padding(
                padding: const EdgeInsets.all(2),
                child: Icon(
                  Icons.download_rounded,
                  size: 14,
                  color: colorScheme.primary,
                ),
              ),
            ),
          ),
        ],
      ],
    );
    // Tạo tệp: dòng thứ hai nêu thư mục đích để biết tệp nằm ở đâu (tối đa 2 dòng cho mục này)
    if (tc.name == 'write_file' && path.isNotEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          row,
          Padding(
            padding: const EdgeInsets.only(left: 20, top: 1),
            child: Text(
              shortParentDir(path),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textTheme.labelSmall?.copyWith(
                fontFamily: 'monospace',
                fontSize: 10,
                color: colorScheme.onSurfaceVariant.withValues(alpha: 0.8),
              ),
            ),
          ),
        ],
      );
    }
    return row;
  }
}
