import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/chat/domain/turn_actions.dart';
import 'package:muop_agent/features/server_files/presentation/server_file_browser_sheet.dart';
import 'package:muop_agent/features/sessions/presentation/agent_presentation.dart';
import 'package:muop_agent/features/subagents/domain/subagent_model_parser.dart';

String _localTime(DateTime time) {
  final t = time.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(t.day)}/${two(t.month)}/${t.year} ${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
}

/// Chi tiết của action được chọn trong Chat Canvas hoặc tab Actions của subagent.
/// Hiển thị Thought Process, Tool Calls (kèm nút Xem Change/Diff), Output/Content, Model & Token của bước.
Future<void> showAgentStepDetailSheet(
  BuildContext context,
  TurnAction action, {
  void Function(String filePath, GroupedFileChange? change)?
  onInspectFileChange,
  ValueChanged<String>? onDownloadFile,
}) {
  final step = action.step;
  final result = action.resultStep;
  final tool = action.toolCall;
  final tools = tool == null ? step.toolCalls : [tool];
  final title = tool == null
      ? (step.vietnameseTitle.isNotEmpty ? step.vietnameseTitle : step.type)
      : '${tool.args['ToolName'] ?? tool.name}';
  final output = (result ?? step).content.trim();
  final colorScheme = Theme.of(context).colorScheme;
  final textTheme = Theme.of(context).textTheme;

  void inspectPath(BuildContext ctx, String path) {
    Navigator.of(ctx).pop();
    if (onInspectFileChange != null) {
      onInspectFileChange(path, null);
    } else {
      ServerFileBrowserSheet.showFilePreviewAndDiff(
        context,
        filePath: path,
        onDownloadFile: onDownloadFile ?? (_) {},
      );
    }
  }

  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: colorScheme.surfaceContainer,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (ctx) {
      final totalStepTokens = step.inputTokens + step.outputTokens;
      final modelInfo = step.model.isNotEmpty
          ? parseSubagentModelInfo(
              rawModel: step.model,
              explicitEffort: step.modelEffort,
              fallbackProvider: step.provider,
            )
          : null;
      return DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.68,
        minChildSize: 0.4,
        maxChildSize: 0.94,
        builder: (context, scrollController) {
          return ListView(
            controller: scrollController,
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 24),
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(
                    color: colorScheme.outlineVariant,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              Row(
                children: [
                  Icon(step.icon, size: 20, color: colorScheme.primary),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Bước #${step.stepIndex} • $title',
                      style: textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close_rounded),
                    tooltip: 'Đóng',
                    onPressed: () => Navigator.of(ctx).pop(),
                  ),
                ],
              ),
              if (modelInfo != null || totalStepTokens > 0) ...[
                const SizedBox(height: 6),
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
              ],
              const Divider(height: 20),
              if (result == null && step.thinking.trim().isNotEmpty) ...[
                _StepSectionHeader(
                  title: 'Quá trình suy nghĩ (Thought Process)',
                  onCopy: () => _copyWithToast(ctx, step.thinking.trim()),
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
                                tc.summaryLabel.isNotEmpty
                                    ? '${tc.name} — ${tc.summaryLabel}'
                                    : tc.name,
                                style: textTheme.labelMedium?.copyWith(
                                  fontFamily: 'monospace',
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            if ((tc.targetPath ?? '${tc.args['Path'] ?? ''}')
                                .trim()
                                .startsWith('/'))
                              FilledButton.tonalIcon(
                                onPressed: () {
                                  final p =
                                      (tc.targetPath ??
                                              '${tc.args['Path'] ?? ''}')
                                          .trim();
                                  inspectPath(ctx, p);
                                },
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
                        if (result == null &&
                            tc.resultBrief.trim().isNotEmpty) ...[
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
                      : () => _copyWithToast(ctx, output),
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
        },
      );
    },
  );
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
