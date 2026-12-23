import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';

/// Các chip cùng một hàng dùng chung kích thước, kể cả cặp In/Out.
enum ChatChipSize {
  regular(
    padding: EdgeInsets.symmetric(horizontal: 10, vertical: 5),
    icon: 14.5,
    gap: 6,
    radius: 12,
    spacing: 8,
    runSpacing: 6,
  ),
  mobile(
    padding: EdgeInsets.symmetric(horizontal: 7, vertical: 3),
    minHeight: 22,
    icon: 13,
    gap: 4,
    radius: 8,
    fontSize: 11,
    lineHeight: 1.15,
    spacing: 5,
    runSpacing: 4,
  ),
  compact(
    padding: EdgeInsets.symmetric(horizontal: 6, vertical: 2),
    icon: 10.5,
    gap: 3,
    radius: 8,
    fontSize: 9.5,
    lineHeight: 1.1,
    spacing: 4,
    runSpacing: 3,
  );

  const ChatChipSize({
    required this.padding,
    required this.icon,
    required this.gap,
    required this.radius,
    required this.spacing,
    required this.runSpacing,
    this.minHeight = 0,
    this.fontSize,
    this.lineHeight,
  });

  final EdgeInsets padding;
  final double minHeight;
  final double icon;
  final double gap;
  final double radius;
  final double spacing;
  final double runSpacing;
  final double? fontSize;
  final double? lineHeight;
}

class ChatChip extends StatelessWidget {
  const ChatChip({
    super.key,
    required this.size,
    required this.icon,
    required this.label,
    this.onTap,
    this.iconColor,
    this.textColor,
    this.backgroundColor,
    this.borderColor,
  });

  final ChatChipSize size;
  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final Color? iconColor;
  final Color? textColor;
  final Color? backgroundColor;
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final radius = BorderRadius.circular(size.radius);
    final highContrast = MediaQuery.highContrastOf(context);
    final chip = Container(
      constraints: BoxConstraints(minHeight: size.minHeight),
      padding: size.padding,
      decoration: BoxDecoration(
        color: highContrast
            ? scheme.surfaceContainerHigh
            : backgroundColor ?? context.glassSubtleFill,
        borderRadius: radius,
        border: Border.all(
          color: highContrast
              ? scheme.outline
              : borderColor ?? scheme.outlineVariant.withAlpha(140),
          width: 0.8,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            icon,
            size: size.icon,
            color: highContrast
                ? scheme.onSurface
                : iconColor ?? scheme.primary,
          ),
          SizedBox(width: size.gap),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                fontSize: size.fontSize,
                height: size.lineHeight,
                fontWeight: FontWeight.w600,
                color: highContrast
                    ? scheme.onSurface
                    : textColor ?? scheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
    if (onTap == null) return chip;
    return InkWell(borderRadius: radius, onTap: onTap, child: chip);
  }
}
