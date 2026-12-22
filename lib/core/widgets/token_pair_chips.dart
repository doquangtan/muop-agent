import 'dart:convert';

import 'package:material_ui/material_ui.dart';

/// Định dạng gọn số token (vd. `0`, `842`, `1.2k`, `45k`, `1.25M`).
String formatCompactTokenCount(int count) {
  if (count <= 0) return '0';
  if (count < 1000) return '$count';
  if (count < 10000) return '${(count / 1000).toStringAsFixed(1)}k';
  if (count < 1000000) return '${(count / 1000).toStringAsFixed(0)}k';
  return '${(count / 1000000).toStringAsFixed(2)}M';
}

/// Định dạng đầy đủ có dấu phẩy hàng nghìn cho tooltip (vd. `12,450`).
String formatExactTokenCount(int count) {
  final s = (count < 0 ? 0 : count).toString();
  final buf = StringBuffer();
  for (var i = 0; i < s.length; i++) {
    if (i > 0 && (s.length - i) % 3 == 0) {
      buf.write(',');
    }
    buf.write(s[i]);
  }
  return buf.toString();
}

/// Ước lượng nhẹ số token của prompt người dùng khi provider không trả `usage` cho bước USER_INPUT.
int estimatePromptTokens(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return 0;
  final bytes = utf8.encode(trimmed).length;
  return (bytes / 4).ceil().clamp(1, 100000000);
}

/// Cặp chip đồng bộ kiểu dáng với chip `actions` hiển thị **Total Input Token** và **Total Output Token**
/// trên:
/// - Bong bóng chat Người dùng & AI phản hồi
/// - Banner Task (`compact: true`)
/// - Tab Tệp đã cập nhật (Changes)
class TokenPairChips extends StatelessWidget {
  const TokenPairChips({
    super.key,
    required this.inputTokens,
    required this.outputTokens,
    this.cacheTokens = 0,
    this.tooltipPrefix = '',
    this.compact = false,
    this.inputColor,
    this.outputColor,
    this.textColor,
    this.backgroundColor,
    this.borderColor,
    this.inputKey,
    this.outputKey,
  });

  final int inputTokens;
  final int outputTokens;
  final int cacheTokens;
  final String tooltipPrefix;
  final bool compact;
  final Color? inputColor;
  final Color? outputColor;
  final Color? textColor;
  final Color? backgroundColor;
  final Color? borderColor;
  final Key? inputKey;
  final Key? outputKey;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final defaultBg = isDark
        ? Colors.white.withValues(alpha: 0.06)
        : Colors.black.withValues(alpha: 0.04);
    final defaultBorder = colorScheme.outlineVariant.withAlpha(140);
    final resolvedBg = backgroundColor ?? defaultBg;
    final resolvedBorder = borderColor ?? defaultBorder;
    final resolvedText = textColor ?? colorScheme.onSurface;
    final inIconColor = inputColor ?? colorScheme.primary;
    final outIconColor = outputColor ?? colorScheme.tertiary;

    final prefix = tooltipPrefix.trim().isEmpty ? '' : '$tooltipPrefix · ';
    final cacheSuffix = cacheTokens > 0
        ? ' (Cache: ${formatExactTokenCount(cacheTokens)})'
        : '';

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _TokenActionChip(
          key: inputKey,
          icon: Icons.arrow_upward_rounded,
          label: 'In ${formatCompactTokenCount(inputTokens)}',
          tooltip:
              '${prefix}Total input token: ${formatExactTokenCount(inputTokens)}$cacheSuffix',
          iconColor: inIconColor,
          textColor: resolvedText,
          backgroundColor: resolvedBg,
          borderColor: resolvedBorder,
          compact: compact,
        ),
        SizedBox(width: compact ? 4 : 8),
        _TokenActionChip(
          key: outputKey,
          icon: Icons.arrow_downward_rounded,
          label: 'Out ${formatCompactTokenCount(outputTokens)}',
          tooltip:
              '${prefix}Total output token: ${formatExactTokenCount(outputTokens)}',
          iconColor: outIconColor,
          textColor: resolvedText,
          backgroundColor: resolvedBg,
          borderColor: resolvedBorder,
          compact: compact,
        ),
      ],
    );
  }
}

class _TokenActionChip extends StatelessWidget {
  const _TokenActionChip({
    super.key,
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.iconColor,
    required this.textColor,
    required this.backgroundColor,
    required this.borderColor,
    required this.compact,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final Color iconColor;
  final Color textColor;
  final Color backgroundColor;
  final Color borderColor;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Tooltip(
      message: tooltip,
      child: Container(
        padding: compact
            ? const EdgeInsets.symmetric(horizontal: 6, vertical: 2)
            : const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: backgroundColor,
          borderRadius: BorderRadius.circular(compact ? 8 : 12),
          border: Border.all(
            color: borderColor,
            width: 0.8,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: compact ? 10.5 : 14.5,
              color: iconColor,
            ),
            SizedBox(width: compact ? 3 : 6),
            Text(
              label,
              style: textTheme.labelSmall?.copyWith(
                fontSize: compact ? 9.5 : null,
                fontWeight: FontWeight.w600,
                color: textColor,
                height: compact ? 1.1 : null,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
