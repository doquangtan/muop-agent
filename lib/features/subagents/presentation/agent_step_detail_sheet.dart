import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/widgets/glass_scaffold.dart';
import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/chat/domain/turn_actions.dart';
import 'package:muop_agent/features/server_files/presentation/server_file_browser_sheet.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/sessions/presentation/agent_presentation.dart';
import 'package:muop_agent/features/subagents/domain/subagent_model_parser.dart';

String _localTime(DateTime time) {
  final t = time.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(t.day)}/${two(t.month)}/${t.year} ${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
}

String _toolCardTitle(ToolCallInfo tc) {
  final raw = tc.summaryLabel.trim();
  if (raw.isEmpty) return tc.name;
  for (final sep in const [': ', ' — ', ' - ']) {
    final prefix = '${tc.name}$sep';
    if (raw.startsWith(prefix)) {
      final clean = raw.substring(prefix.length).trim();
      return clean.isNotEmpty ? '${tc.name} — $clean' : tc.name;
    }
  }
  return raw == tc.name ? tc.name : '${tc.name} — $raw';
}

String _stepDetailHeading(TurnAction action) {
  final step = action.step;
  final tool = action.toolCall;
  final title = tool == null
      ? (step.vietnameseTitle.isNotEmpty ? step.vietnameseTitle : step.type)
      : '${tool.args['ToolName'] ?? tool.name}';
  return 'Bước #${step.stepIndex} • $title';
}

/// Chi tiết của action được chọn trong Chat Canvas hoặc tab Actions của sub-agent.
/// - Mobile (`width < 760`): push trang riêng [AgentStepDetailScreen] (không chồng modal).
/// - Desktop (`width >= 760`): mở Dialog căn giữa đồng nhất phong cách với màn Actions.
Future<void> showAgentStepDetailSheet(
  BuildContext context,
  TurnAction action, {
  void Function(String filePath, GroupedFileChange? change)?
  onInspectFileChange,
  ValueChanged<String>? onDownloadFile,
}) {
  final size = MediaQuery.sizeOf(context);
  final isMobile = size.width < 760;

  if (isMobile) {
    return Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => AgentStepDetailScreen(
          action: action,
          onInspectFileChange: onInspectFileChange,
          onDownloadFile: onDownloadFile,
        ),
      ),
    );
  }

  final colorScheme = Theme.of(context).colorScheme;
  final textTheme = Theme.of(context).textTheme;
  final heading = _stepDetailHeading(action);

  return showDialog<void>(
    context: context,
    builder: (dialogCtx) {
      return Dialog(
        key: const Key('agent-step-detail-dialog'),
        backgroundColor: colorScheme.surfaceContainer,
        surfaceTintColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(
            color: colorScheme.outlineVariant.withValues(alpha: 0.75),
            width: 0.9,
          ),
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: 740,
            maxHeight: size.height * 0.86,
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 14, 12, 12),
                  child: Row(
                    children: [
                      Icon(
                        action.step.icon,
                        size: 20,
                        color: colorScheme.primary,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          heading,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close_rounded, size: 20),
                        tooltip: 'Đóng',
                        onPressed: () => Navigator.of(dialogCtx).pop(),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: _AgentStepDetailBody(
                    action: action,
                    parentContext: context,
                    onInspectFileChange: onInspectFileChange,
                    onDownloadFile: onDownloadFile,
                    padding: const EdgeInsets.fromLTRB(20, 14, 20, 24),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

/// Trang riêng cho chi tiết một action trên mobile (đẩy lên bằng [Navigator.push]).
class AgentStepDetailScreen extends StatelessWidget {
  const AgentStepDetailScreen({
    super.key,
    required this.action,
    this.onInspectFileChange,
    this.onDownloadFile,
  });

  final TurnAction action;
  final void Function(String filePath, GroupedFileChange? change)?
  onInspectFileChange;
  final ValueChanged<String>? onDownloadFile;

  @override
  Widget build(BuildContext context) {
    final heading = _stepDetailHeading(action);
    return GlassScreenScaffold(
      key: const Key('agent-step-detail-screen'),
      title: heading,
      body: SafeArea(
        top: false,
        child: _AgentStepDetailBody(
          action: action,
          parentContext: context,
          onInspectFileChange: onInspectFileChange,
          onDownloadFile: onDownloadFile,
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
        ),
      ),
    );
  }
}

class _AgentStepDetailBody extends StatelessWidget {
  const _AgentStepDetailBody({
    required this.action,
    required this.parentContext,
    this.onInspectFileChange,
    this.onDownloadFile,
    required this.padding,
  });

  final TurnAction action;
  final BuildContext parentContext;
  final void Function(String filePath, GroupedFileChange? change)?
  onInspectFileChange;
  final ValueChanged<String>? onDownloadFile;
  final EdgeInsetsGeometry padding;

  void _inspectPath(BuildContext ctx, String path) {
    Navigator.of(ctx).pop();
    if (onInspectFileChange != null) {
      onInspectFileChange!(path, null);
    } else {
      ServerFileBrowserSheet.showFilePreviewAndDiff(
        parentContext,
        filePath: path,
        onDownloadFile: onDownloadFile ?? (_) {},
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final step = action.step;
    final result = action.resultStep;
    final tool = action.toolCall;
    final tools = tool == null ? step.toolCalls : [tool];
    final output = (result ?? step).content.trim();
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final totalStepTokens = step.inputTokens + step.outputTokens;
    final modelInfo = step.model.isNotEmpty
        ? parseSubagentModelInfo(
            rawModel: step.model,
            explicitEffort: step.modelEffort,
            fallbackProvider: step.provider,
          )
        : null;

    return ListView(
      padding: padding,
      children: [
        if (modelInfo != null || totalStepTokens > 0) ...[
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              if (modelInfo != null && modelInfo.hasModel)
                _StepMetaChip(
                  icon: Icons.memory_rounded,
                  label: [
                    if (modelInfo.providerLabel.isNotEmpty)
                      '${modelInfo.providerLabel} · ',
                    modelInfo.displayModel,
                    if (modelInfo.hasEffort)
                      ' (${ModelGroup.effortLabel(modelInfo.effortKey)})',
                  ].join(),
                ),
              if (totalStepTokens > 0)
                _StepMetaChip(
                  icon: Icons.token_outlined,
                  label:
                      '${formatCompactTokens(totalStepTokens)} tokens (In ${formatCompactTokens(step.inputTokens)} · Out ${formatCompactTokens(step.outputTokens)})',
                ),
            ],
          ),
          const Divider(height: 20),
        ],
        if (result == null && step.thinking.trim().isNotEmpty) ...[
          _StepSectionHeader(
            title: 'Quá trình suy nghĩ (Thought Process)',
            onCopy: () => _copyWithToast(context, step.thinking.trim()),
          ),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: colorScheme.outlineVariant),
            ),
            child: SelectableText(
              step.thinking.trim(),
              style: textTheme.bodySmall?.copyWith(height: 1.45),
            ),
          ),
          const SizedBox(height: 14),
        ],
        if (tools.isNotEmpty) ...[
          Text(
            'Công cụ đã gọi (${tools.length})',
            style: textTheme.labelMedium?.copyWith(
              fontWeight: FontWeight.w800,
              color: colorScheme.primary,
            ),
          ),
          const SizedBox(height: 6),
          for (final tc in tools)
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: colorScheme.outlineVariant),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          _toolCardTitle(tc),
                          style: textTheme.labelMedium?.copyWith(
                            fontFamily: 'monospace',
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      if (toolTargetPath(tc).startsWith('/'))
                        FilledButton.tonalIcon(
                          onPressed: () =>
                              _inspectPath(context, toolTargetPath(tc)),
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          icon: const Icon(
                            Icons.difference_outlined,
                            size: 14,
                          ),
                          label: const Text(
                            'Xem Change',
                            style: TextStyle(fontSize: 11.5),
                          ),
                        ),
                    ],
                  ),
                  if (tc.args.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    for (final e in tc.args.entries)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 3),
                        child: SelectableText(
                          '${e.key}: ${e.value}',
                          style: textTheme.labelSmall?.copyWith(
                            fontFamily: 'monospace',
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                  ],
                  if (result == null && tc.resultBrief.trim().isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: colorScheme.surfaceContainerLowest,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: SelectableText(
                        tc.resultBrief.trim(),
                        style: textTheme.labelSmall?.copyWith(
                          fontFamily: 'monospace',
                          color: colorScheme.onSurface,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
        ],
        if (result != null || output.isNotEmpty) ...[
          const SizedBox(height: 8),
          _StepSectionHeader(
            title: result?.agyResultLabel ?? 'Nội dung / Kết quả',
            onCopy: output.isEmpty
                ? null
                : () => _copyWithToast(context, output),
          ),
          if (result != null) ...[
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                _StepMetaChip(
                  icon: Icons.schedule_rounded,
                  label: 'Bắt đầu ${_localTime(result.createdAt)}',
                ),
                if (result.agyResult?.completedAt case final end?)
                  _StepMetaChip(
                    icon: Icons.done_rounded,
                    label: 'Kết thúc ${_localTime(end)}',
                  ),
                if (result.agyDuration.isNotEmpty)
                  _StepMetaChip(
                    icon: Icons.timer_outlined,
                    label: 'Thời lượng ${result.agyDuration}',
                  ),
                if (result.inputTokens + result.outputTokens > 0)
                  _StepMetaChip(
                    icon: Icons.token_outlined,
                    label:
                        '${formatCompactTokens(result.inputTokens + result.outputTokens)} tokens',
                  ),
              ],
            ),
          ],
          const SizedBox(height: 6),
          if (output.isEmpty)
            Text(
              result?.status == 'RUNNING'
                  ? 'Công cụ đang chạy…'
                  : 'Công cụ không trả về nội dung.',
            )
          else
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: colorScheme.outlineVariant),
              ),
              child: SelectableText(
                output,
                style: textTheme.bodySmall?.copyWith(
                  fontFamily: 'monospace',
                  height: 1.4,
                ),
              ),
            ),
        ],
      ],
    );
  }
}

void _copyWithToast(BuildContext context, String text) {
  Clipboard.setData(ClipboardData(text: text));
  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
    const SnackBar(
      content: Text('Đã sao chép vào bộ nhớ tạm'),
      duration: Duration(seconds: 1),
    ),
  );
}

class _StepSectionHeader extends StatelessWidget {
  const _StepSectionHeader({required this.title, required this.onCopy});

  final String title;
  final VoidCallback? onCopy;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Row(
      children: [
        Expanded(
          child: Text(
            title,
            style: textTheme.labelMedium?.copyWith(
              fontWeight: FontWeight.w800,
              color: colorScheme.primary,
            ),
          ),
        ),
        if (onCopy != null)
          IconButton(
            onPressed: onCopy,
            tooltip: 'Sao chép',
            visualDensity: VisualDensity.compact,
            icon: Icon(
              Icons.copy_rounded,
              size: 15,
              color: colorScheme.onSurfaceVariant,
            ),
          ),
      ],
    );
  }
}

class _StepMetaChip extends StatelessWidget {
  const _StepMetaChip({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: scheme.onSurfaceVariant),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              label,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
