import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/checklist_steps.dart';
import 'package:muop_agent/features/chat/domain/turn_actions.dart';
import 'package:muop_agent/features/subagents/domain/subagent_detail_models.dart';

enum _ActionFilter {
  all('Tất cả'),
  tools('Công cụ'),
  thinking('Suy nghĩ'),
  text('Phản hồi');

  const _ActionFilter(this.label);
  final String label;
}

/// Tab **Actions** hợp nhất: gom toàn bộ công cụ, suy nghĩ và phản hồi của sub-agent vào 1 dòng thời gian
/// rõ ràng (loại bỏ trùng lặp giữa "Công cụ đã gọi" và "Lịch sử"), có bộ lọc nhanh và chạm xem chi tiết bước.
class SubagentActionsTab extends StatefulWidget {
  const SubagentActionsTab({
    super.key,
    required this.detail,
    required this.onTapAction,
    this.scrollController,
  });

  final SubagentDetail detail;
  final ValueChanged<TurnAction> onTapAction;
  final ScrollController? scrollController;

  @override
  State<SubagentActionsTab> createState() => _SubagentActionsTabState();
}

class _SubagentActionsTabState extends State<SubagentActionsTab> {
  _ActionFilter _filter = _ActionFilter.all;
  bool _newestFirst = true;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    // Loại bỏ bước USER_INPUT đầu tiên (vì đã có tab Prompt đầy đủ riêng), giữ mọi tương tác thực thi
    final workSteps = [
      for (final s in widget.detail.steps)
        if (s.type != 'USER_INPUT') s,
    ];
    final allActions = buildTurnActions(workSteps);
    final filtered = [
      for (final a in allActions)
        if (_matchesFilter(a)) a,
    ];
    final ordered = _newestFirst ? filtered.reversed.toList() : filtered;

    final toolCount = allActions
        .where((a) => a.kind == TurnActionKind.tool)
        .length;
    final thinkingCount = allActions
        .where((a) => a.kind == TurnActionKind.thinking)
        .length;
    final textCount = allActions
        .where((a) => a.kind == TurnActionKind.text)
        .length;

    return ListView(
      key: const Key('subagent-actions-list'),
      controller: widget.scrollController,
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 24),
      children: [
        // Thanh bộ lọc nhanh + đảo thứ tự
        Row(
          children: [
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    _FilterChipPill(
                      label: 'Tất cả (${allActions.length})',
                      selected: _filter == _ActionFilter.all,
                      onTap: () => setState(() => _filter = _ActionFilter.all),
                    ),
                    const SizedBox(width: 6),
                    _FilterChipPill(
                      label: 'Công cụ ($toolCount)',
                      selected: _filter == _ActionFilter.tools,
                      onTap: () =>
                          setState(() => _filter = _ActionFilter.tools),
                    ),
                    if (thinkingCount > 0) ...[
                      const SizedBox(width: 6),
                      _FilterChipPill(
                        label: 'Suy nghĩ ($thinkingCount)',
                        selected: _filter == _ActionFilter.thinking,
                        onTap: () =>
                            setState(() => _filter = _ActionFilter.thinking),
                      ),
                    ],
                    if (textCount > 0) ...[
                      const SizedBox(width: 6),
                      _FilterChipPill(
                        label: 'Phản hồi ($textCount)',
                        selected: _filter == _ActionFilter.text,
                        onTap: () =>
                            setState(() => _filter = _ActionFilter.text),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(width: 6),
            Tooltip(
              message: _newestFirst
                  ? 'Đang xem mới nhất trước (bấm để xem từ đầu)'
                  : 'Đang xem từ đầu (bấm để xem mới nhất trước)',
              child: InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => setState(() => _newestFirst = !_newestFirst),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: scheme.outlineVariant.withAlpha(110),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _newestFirst
                            ? Icons.south_rounded
                            : Icons.north_rounded,
                        size: 13,
                        color: scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 3),
                      Text(
                        _newestFirst ? 'Mới nhất' : 'Từ đầu',
                        style: textTheme.labelSmall?.copyWith(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (ordered.isEmpty)
          _EmptyActionsState(
            isPlanned: widget.detail.isPlanned,
            isRunning: widget.detail.isRunning,
            filteredEmpty: allActions.isNotEmpty,
          )
        else ...[
          if (widget.detail.totalSteps > widget.detail.steps.length)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                'Đang hiển thị ${widget.detail.steps.length}/${widget.detail.totalSteps} bước gần nhất',
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          for (var i = 0; i < ordered.length; i++)
            _ActionRowCard(
              action: ordered[i],
              onTap: () => widget.onTapAction(ordered[i]),
            ),
        ],
      ],
    );
  }

  bool _matchesFilter(TurnAction action) {
    switch (_filter) {
      case _ActionFilter.all:
        return true;
      case _ActionFilter.tools:
        return action.kind == TurnActionKind.tool;
      case _ActionFilter.thinking:
        return action.kind == TurnActionKind.thinking;
      case _ActionFilter.text:
        return action.kind == TurnActionKind.text ||
            action.kind == TurnActionKind.system;
    }
  }
}

class _FilterChipPill extends StatelessWidget {
  const _FilterChipPill({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: selected
              ? scheme.primaryContainer
              : scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected
                ? scheme.primary.withAlpha(150)
                : scheme.outlineVariant.withAlpha(100),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: selected
                ? scheme.onPrimaryContainer
                : scheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

class _EmptyActionsState extends StatelessWidget {
  const _EmptyActionsState({
    required this.isPlanned,
    required this.isRunning,
    required this.filteredEmpty,
  });

  final bool isPlanned;
  final bool isRunning;
  final bool filteredEmpty;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final message = filteredEmpty
        ? 'Không có hành động nào khớp bộ lọc đang chọn.'
        : isPlanned
        ? 'Công việc chưa bắt đầu nên chưa có bước thực thi nào.'
        : isRunning
        ? 'Sub-agent đang khởi động và suy luận bước đầu tiên…'
        : 'Chưa ghi nhận hành động nào từ sub-agent này.';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 12),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.auto_awesome_outlined,
              size: 26,
              color: scheme.onSurfaceVariant.withAlpha(150),
            ),
            const SizedBox(height: 8),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

class _ActionRowCard extends StatelessWidget {
  const _ActionRowCard({required this.action, required this.onTap});

  final TurnAction action;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final local = action.step.createdAt.toLocal();
    final clock =
        '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}:${local.second.toString().padLeft(2, '0')}';

    final visual = _describeAction(context, action);

    return Padding(
      padding: const EdgeInsets.only(bottom: 7),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: scheme.outlineVariant.withAlpha(80)),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                margin: const EdgeInsets.only(top: 1),
                padding: const EdgeInsets.all(5),
                decoration: BoxDecoration(
                  color: visual.color.withAlpha(28),
                  borderRadius: BorderRadius.circular(7),
                ),
                child: Icon(visual.icon, size: 14, color: visual.color),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1.5,
                          ),
                          decoration: BoxDecoration(
                            color: visual.color.withAlpha(24),
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Text(
                            visual.verb,
                            style: textTheme.labelSmall?.copyWith(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              color: visual.color,
                            ),
                          ),
                        ),
                        const Spacer(),
                        Text(
                          '#${action.step.stepIndex} · $clock',
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 10,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                    if (visual.summary.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        visual.summary,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.bodySmall?.copyWith(
                          fontFamily: visual.monospace ? 'monospace' : null,
                          fontSize: visual.monospace ? 11.5 : 12.5,
                          fontStyle: action.kind == TurnActionKind.thinking
                              ? FontStyle.italic
                              : null,
                          color: action.kind == TurnActionKind.thinking
                              ? scheme.onSurfaceVariant
                              : scheme.onSurface,
                          height: 1.35,
                        ),
                      ),
                    ],
                    if (visual.resultBrief.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        '↳ ${visual.resultBrief}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.labelSmall?.copyWith(
                          fontFamily: 'monospace',
                          fontSize: 10.5,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 4),
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Icon(
                  Icons.chevron_right_rounded,
                  size: 16,
                  color: scheme.onSurfaceVariant.withAlpha(130),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

({
  IconData icon,
  Color color,
  String verb,
  String summary,
  String resultBrief,
  bool monospace,
})
_describeAction(BuildContext context, TurnAction action) {
  final scheme = Theme.of(context).colorScheme;
  switch (action.kind) {
    case TurnActionKind.tool:
      final tc = action.toolCall!;
      final brief =
          action.resultStep != null ||
              action.step.provider == 'agy' ||
              tc.toolUseId.startsWith('agy:')
          ? ''
          : tc.resultBrief;
      final path =
          (tc.targetPath ??
                  '${tc.args['Path'] ?? tc.args['file_path'] ?? tc.args['path'] ?? ''}')
              .trim();
      final basename = path.isNotEmpty ? path.split('/').last : '';
      switch (tc.name) {
        case 'call_mcp_tool':
          return (
            icon: Icons.build_outlined,
            color: scheme.tertiary,
            verb: 'MCP',
            summary: '${tc.args['ToolName'] ?? tc.summaryLabel}',
            resultBrief: brief,
            monospace: true,
          );
        case 'read_file':
        case 'Read':
        case 'view_file_outline':
          return (
            icon: Icons.description_outlined,
            color: scheme.primary,
            verb: 'Đọc tệp',
            summary: basename.isNotEmpty ? basename : tc.summaryLabel,
            resultBrief: brief,
            monospace: true,
          );
        case 'edit_file':
        case 'Edit':
        case 'apply_patch':
          return (
            icon: Icons.edit_note_rounded,
            color: context.status.warning,
            verb: 'Sửa tệp',
            summary: basename.isNotEmpty ? basename : tc.summaryLabel,
            resultBrief: brief,
            monospace: true,
          );
        case 'write_file':
        case 'Write':
          return (
            icon: Icons.note_add_outlined,
            color: context.status.success,
            verb: 'Tạo tệp',
            summary: basename.isNotEmpty ? basename : tc.summaryLabel,
            resultBrief: brief,
            monospace: true,
          );
        case 'run_command':
        case 'Bash':
        case 'shell':
        case 'exec':
        case 'exec_command':
        case 'shell_command':
          final cmd =
              '${tc.args['CommandLine'] ?? tc.args['command'] ?? tc.args['cmd'] ?? ''}'
                  .trim();
          return (
            icon: Icons.terminal_rounded,
            color: scheme.secondary,
            verb: 'Chạy lệnh',
            summary: cmd.isNotEmpty ? cmd : tc.summaryLabel,
            resultBrief: brief,
            monospace: true,
          );
        case 'grep_search':
        case 'Grep':
        case 'Glob':
        case 'find_by_name':
          final q =
              '${tc.args['Query'] ?? tc.args['pattern'] ?? tc.args['Pattern'] ?? ''}'
                  .trim();
          return (
            icon: Icons.search_rounded,
            color: scheme.primary,
            verb: 'Tìm kiếm',
            summary: q.isNotEmpty ? q : tc.summaryLabel,
            resultBrief: brief,
            monospace: true,
          );
        case 'web_search':
        case 'search_web':
          return (
            icon: Icons.public_rounded,
            color: scheme.primary,
            verb: 'Tìm web',
            summary: '${tc.args['query'] ?? tc.summaryLabel}'.trim(),
            resultBrief: brief,
            monospace: false,
          );
        case 'invoke_subagent':
        case 'Agent':
        case 'Task':
          return (
            icon: Icons.call_split_rounded,
            color: scheme.tertiary,
            verb: 'Gọi sub-agent',
            summary:
                '${tc.args['Role'] ?? tc.args['description'] ?? tc.args['subagent_type'] ?? tc.summaryLabel}'
                    .trim(),
            resultBrief: brief,
            monospace: false,
          );
        case 'update_steps':
        case 'TodoWrite':
          final parsed = parseSnapshotChecklist(tc);
          final summary = (parsed != null && parsed.isNotEmpty)
              ? '${parsed.where((e) => e.isDone).length}/${parsed.length} bước hoàn tất'
              : tc.summaryLabel;
          return (
            icon: Icons.checklist_rounded,
            color: scheme.primary,
            verb: 'Checklist',
            summary: summary,
            resultBrief: brief,
            monospace: false,
          );
        default:
          return (
            icon: Icons.build_circle_outlined,
            color: scheme.tertiary,
            verb: tc.name,
            summary: tc.summaryLabel.isNotEmpty ? tc.summaryLabel : tc.name,
            resultBrief: brief,
            monospace: true,
          );
      }
    case TurnActionKind.thinking:
      return (
        icon: Icons.psychology_alt_rounded,
        color: scheme.tertiary,
        verb: 'Suy luận',
        summary: action.step.thinking.trim(),
        resultBrief: '',
        monospace: false,
      );
    case TurnActionKind.text:
      return (
        icon: Icons.chat_bubble_outline_rounded,
        color: context.status.success,
        verb: 'Phản hồi',
        summary: action.step.content.trim(),
        resultBrief: '',
        monospace: false,
      );
    case TurnActionKind.system:
      return (
        icon: Icons.hub_rounded,
        color: scheme.secondary,
        verb: 'Hệ thống',
        summary: action.step.content.trim(),
        resultBrief: '',
        monospace: false,
      );
    case TurnActionKind.other:
      return (
        icon: Icons.circle_outlined,
        color: scheme.onSurfaceVariant,
        verb: action.step.type,
        summary: action.step.vietnameseTitle.isNotEmpty
            ? action.step.vietnameseTitle
            : action.step.vietnameseDetail,
        resultBrief: '',
        monospace: false,
      );
  }
}
