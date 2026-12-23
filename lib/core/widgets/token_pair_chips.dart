import 'dart:convert';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/widgets/chat_chip.dart';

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

/// Số token trong bong bóng chat, banner tác vụ và tab tệp đã cập nhật.
class TokenPairChips extends StatelessWidget {
  const TokenPairChips({
    super.key,
    required this.inputTokens,
    required this.outputTokens,
    this.cacheTokens = 0,
    this.tooltipPrefix = '',
    this.size = ChatChipSize.regular,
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
  final ChatChipSize size;
  final Color? inputColor;
  final Color? outputColor;
  final Color? textColor;
  final Color? backgroundColor;
  final Color? borderColor;
  final Key? inputKey;
  final Key? outputKey;

  @override
  Widget build(BuildContext context) {
    final prefix = tooltipPrefix.trim().isEmpty ? '' : '$tooltipPrefix · ';
    final cacheSuffix = cacheTokens > 0
        ? ' (Cache: ${formatExactTokenCount(cacheTokens)})'
        : '';

    Widget chip({
      required Key? key,
      required IconData icon,
      required Color? color,
      required String label,
      required String tooltip,
    }) => Tooltip(
      key: key,
      message: tooltip,
      child: ChatChip(
        size: size,
        icon: icon,
        iconColor: color,
        label: label,
        textColor: textColor,
        backgroundColor: backgroundColor,
        borderColor: borderColor,
      ),
    );

    return Wrap(
      spacing: size.spacing,
      runSpacing: size.runSpacing,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        chip(
          key: inputKey,
          icon: Icons.arrow_upward_rounded,
          color: inputColor,
          label: 'In ${formatCompactTokenCount(inputTokens)}',
          tooltip:
              '${prefix}Total input token: ${formatExactTokenCount(inputTokens)}$cacheSuffix',
        ),
        chip(
          key: outputKey,
          icon: Icons.arrow_downward_rounded,
          color: outputColor ?? Theme.of(context).colorScheme.tertiary,
          label: 'Out ${formatCompactTokenCount(outputTokens)}',
          tooltip:
              '${prefix}Total output token: ${formatExactTokenCount(outputTokens)}',
        ),
      ],
    );
  }
}
