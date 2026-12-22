import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/subagents/domain/subagent_detail_models.dart';
import 'package:muop_agent/features/subagents/domain/subagent_model_parser.dart';

/// Tab **Prompt & Cấu hình** của `SubagentDetailView`:
/// - Hiển thị đầy đủ **Prompt gọi sub-agent** (không bị cắt 10 dòng / 500 ký tự) + nút Sao chép.
/// - Tiêu chí nghiệm thu & phụ thuộc (nếu là PM task).
/// - Thông số thực thi: Provider, Model yêu cầu vs Model thực thi, Mức độ suy nghĩ,
///   Token chi tiết (Input / Cache / Output / Context), Độ sâu, Thử lại, Fallback history, ID.
class SubagentPromptTab extends StatefulWidget {
  const SubagentPromptTab({
    super.key,
    required this.detail,
    this.scrollController,
  });

  final SubagentDetail detail;
  final ScrollController? scrollController;

  @override
  State<SubagentPromptTab> createState() => _SubagentPromptTabState();
}

class _SubagentPromptTabState extends State<SubagentPromptTab> {
  bool _copiedPrompt = false;

  Future<void> _copyText(String text, {bool isPrompt = false}) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    if (isPrompt) {
      setState(() => _copiedPrompt = true);
      Future<void>.delayed(const Duration(seconds: 2), () {
        if (mounted) setState(() => _copiedPrompt = false);
      });
    } else {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
          content: Text('Đã sao chép vào bộ nhớ tạm'),
          duration: Duration(seconds: 1),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final detail = widget.detail;
    final pm = detail.pmContext;
    final modelInfo = detail.modelInfo;
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    return ListView(
      controller: widget.scrollController,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        // 1. Prompt gọi sub-agent (đầy đủ)
        Row(
          children: [
            Icon(Icons.assignment_outlined, size: 15, color: scheme.primary),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                'Prompt gọi sub-agent',
                style: textTheme.labelLarge?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            if (detail.prompt.trim().isNotEmpty)
              TextButton.icon(
                key: const Key('subagent-copy-prompt-btn'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                ),
                onPressed: () => _copyText(detail.prompt, isPrompt: true),
                icon: Icon(
                  _copiedPrompt ? Icons.check_rounded : Icons.copy_rounded,
                  size: 14,
                ),
                label: Text(
                  _copiedPrompt ? 'Đã sao chép' : 'Sao chép',
                  style: const TextStyle(fontSize: 11.5),
                ),
              ),
          ],
        ),
        const SizedBox(height: 6),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(13),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: scheme.outlineVariant.withValues(alpha: 0.45),
            ),
          ),
          child: detail.prompt.trim().isEmpty
              ? Text(
                  'Không có nội dung prompt được ghi nhận.',
                  style: textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                )
              : SelectableText(
                  detail.prompt.trim(),
                  key: const Key('subagent-full-prompt'),
                  style: textTheme.bodySmall?.copyWith(
                    height: 1.5,
                    color: scheme.onSurface,
                  ),
                ),
        ),

        // 2. Tiêu chí nghiệm thu & Phụ thuộc (PM)
        if (pm != null && pm.dependsOn.isNotEmpty) ...[
          const SizedBox(height: 14),
          Text(
            'Phụ thuộc (${pm.dependsOn.length})',
            style: textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final dep in pm.dependsOn)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(7),
                    border: Border.all(
                      color: scheme.outlineVariant.withValues(alpha: 0.5),
                    ),
                  ),
                  child: Text(
                    dep,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: scheme.onSurface,
                    ),
                  ),
                ),
            ],
          ),
        ],
        if (pm != null && pm.acceptanceCriteria.isNotEmpty) ...[
          const SizedBox(height: 14),
          Text(
            'Tiêu chí nghiệm thu (${pm.acceptanceCriteria.length})',
            style: textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(11),
              border: Border.all(
                color: scheme.outlineVariant.withValues(alpha: 0.45),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final c in pm.acceptanceCriteria)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 5),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          Icons.check_circle_outline_rounded,
                          size: 14,
                          color: context.status.success,
                        ),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            c,
                            style: textTheme.bodySmall?.copyWith(height: 1.4),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],

        // 3. Thông số thực thi & Token chi tiết
        const SizedBox(height: 16),
        Row(
          children: [
            Icon(Icons.tune_rounded, size: 15, color: scheme.primary),
            const SizedBox(width: 6),
            Text(
              'Thông số thực thi',
              style: textTheme.labelLarge?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: scheme.outlineVariant.withValues(alpha: 0.45),
            ),
          ),
          child: Column(
            children: [
              _SpecRow(
                label: 'Provider',
                value: modelInfo.providerLabel.isNotEmpty
                    ? modelInfo.providerLabel
                    : (detail.provider.isNotEmpty
                          ? detail.provider
                          : 'Chưa xác định'),
              ),
              _SpecRow(
                label: 'Model thực thi',
                value: modelInfo.displayModel,
                subValue: detail.bestRawModel.isNotEmpty
                    ? detail.bestRawModel
                    : null,
              ),
              if (detail.requestedModel.isNotEmpty &&
                  detail.requestedModel != detail.assignedModel)
                _SpecRow(
                  label: 'Model yêu cầu ban đầu',
                  value: detail.requestedModel,
                ),
              _SpecRow(
                label: 'Mức độ suy nghĩ',
                value: modelInfo.effortLabel,
                highlight: modelInfo.hasEffort,
              ),
              _SpecRow(
                label: 'Token thực thi',
                value:
                    '${formatCompactTokens(detail.totalTokens)} tổng (In ${formatCompactTokens(detail.totalInputTokens)} · Out ${formatCompactTokens(detail.totalOutputTokens)})',
                subValue:
                    (detail.totalCacheTokens > 0 || detail.contextTokens > 0)
                        ? [
                            if (detail.totalCacheTokens > 0)
                              'Cache: ${formatCompactTokens(detail.totalCacheTokens)}',
                            if (detail.contextTokens > 0)
                              'Ngữ cảnh gần nhất: ${formatCompactTokens(detail.contextTokens)}',
                          ].join(' · ')
                        : null,
              ),
              if (detail.depth > 0)
                _SpecRow(label: 'Độ sâu điều phối', value: 'Tầng ${detail.depth}'),
              if (pm != null)
                _SpecRow(
                  label: 'PM Wave / Độ phức tạp',
                  value: 'Wave ${pm.wave + 1} · ${pm.complexityLabel}',
                ),
              if (pm != null && pm.retriesUsed > 0)
                _SpecRow(
                  label: 'Số lần thử lại',
                  value: '${pm.retriesUsed} lần',
                ),
              if (detail.fallbackAttempts > 0)
                _SpecRow(
                  label: 'Chuyển model dự phòng',
                  value: '${detail.fallbackAttempts} lần',
                ),
              if (detail.taskId.isNotEmpty)
                _SpecRow(
                  label: 'Task ID',
                  value: detail.taskId,
                  monospace: true,
                  onCopy: () => _copyText(detail.taskId),
                ),
              if (detail.childConversationId.isNotEmpty)
                _SpecRow(
                  label: 'Conversation ID',
                  value: detail.childConversationId,
                  monospace: true,
                  onCopy: () => _copyText(detail.childConversationId),
                ),
            ],
          ),
        ),

        if (detail.fallbackHistory.isNotEmpty) ...[
          const SizedBox(height: 14),
          Text(
            'Lịch sử chuyển model dự phòng (${detail.fallbackHistory.length})',
            style: textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.all(11),
            decoration: BoxDecoration(
              color: context.status.warning.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(11),
              border: Border.all(
                color: context.status.warning.withValues(alpha: 0.4),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final h in detail.fallbackHistory)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Text(
                      '• $h',
                      style: textTheme.bodySmall?.copyWith(
                        fontFamily: 'monospace',
                        fontSize: 11.5,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

class _SpecRow extends StatelessWidget {
  const _SpecRow({
    required this.label,
    required this.value,
    this.subValue,
    this.monospace = false,
    this.highlight = false,
    this.onCopy,
  });

  final String label;
  final String value;
  final String? subValue;
  final bool monospace;
  final bool highlight;
  final VoidCallback? onCopy;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 144,
            child: Text(
              label,
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  value,
                  style: textTheme.bodySmall?.copyWith(
                    fontFamily: monospace ? 'monospace' : null,
                    fontWeight: FontWeight.w700,
                    color: highlight ? scheme.primary : scheme.onSurface,
                  ),
                ),
                if (subValue != null && subValue!.isNotEmpty)
                  Text(
                    subValue!,
                    style: textTheme.labelSmall?.copyWith(
                      fontFamily: 'monospace',
                      fontSize: 10.5,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
          ),
          if (onCopy != null)
            InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: onCopy,
              child: Padding(
                padding: const EdgeInsets.all(2),
                child: Icon(
                  Icons.copy_rounded,
                  size: 14,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
