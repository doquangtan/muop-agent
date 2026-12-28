import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/office_map/domain/office_models.dart';

/// Nhãn tiếng Việt mô tả trạng thái hiển thị [OfficeTone] cho Semantics/tooltip.
String officeToneLabel(OfficeTone tone) => switch (tone) {
  OfficeTone.off => 'Đang nghỉ',
  OfficeTone.on => 'Đang hoạt động',
  OfficeTone.done => 'Hoàn tất',
  OfficeTone.failed => 'Lỗi',
  OfficeTone.blocked => 'Bị chặn',
};

/// Nút pin phong cách smart-home cho cảnh văn phòng 2.5D isometric:
/// ô bo góc vuông-tròn chứa icon, badge số đếm tuỳ chọn và nhãn nhỏ bên dưới.
///
/// Chuyển [tone] tại chỗ bằng [AnimatedContainer] + [AnimatedSwitcher] và tự
/// tắt hiệu ứng chuyển động khi [reduceMotionOf] bật.
class OfficePin extends StatelessWidget {
  const OfficePin({
    super.key,
    required this.icon,
    required this.label,
    required this.tone,
    this.badgeCount,
    this.badgeText,
    this.onTap,
    this.semanticsLabel,
    this.size = 44.0,
  });

  final IconData icon;
  final String label;
  final OfficeTone tone;
  final int? badgeCount;

  /// Chuỗi badge tuỳ chỉnh (ví dụ `'Hàng chờ 5'`). Nếu để trống và [badgeCount] > 0
  /// thì badge sẽ hiển thị số đếm.
  final String? badgeText;
  final VoidCallback? onTap;
  final String? semanticsLabel;
  final double size;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final reduceMotion = reduceMotionOf(context);
    final duration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 220);

    final style = _resolveStyle(
      tone: tone,
      scheme: scheme,
      status: status,
      isDark: isDark,
      highContrast: highContrast,
    );

    final trimmedBadgeText = badgeText?.trim();
    final hasBadgeCount = badgeCount != null && badgeCount! > 0;
    final hasBadge =
        (trimmedBadgeText != null && trimmedBadgeText.isNotEmpty) ||
        hasBadgeCount;
    final resolvedBadge =
        (trimmedBadgeText != null && trimmedBadgeText.isNotEmpty)
        ? trimmedBadgeText
        : hasBadgeCount
        ? (badgeCount! > 999 ? '999+' : '$badgeCount')
        : '';

    final effectiveSemantics =
        semanticsLabel ??
        [
          label,
          if (hasBadge)
            (trimmedBadgeText != null && trimmedBadgeText.isNotEmpty)
                ? trimmedBadgeText
                : '$badgeCount',
          officeToneLabel(tone),
        ].join(', ');

    final cornerRadius = BorderRadius.circular(size * 0.30);
    final tileCore = SizedBox(
      width: size,
      height: size,
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.center,
        children: [
          AnimatedContainer(
            key: const ValueKey('office-pin-surface'),
            duration: duration,
            curve: Curves.easeOutCubic,
            width: size,
            height: size,
            decoration: BoxDecoration(
              color: style.fill,
              borderRadius: cornerRadius,
              border: style.dashed
                  ? null
                  : Border.all(
                      color: style.border,
                      width: highContrast ? 1.8 : 1.25,
                    ),
              boxShadow: style.glow
                  ? [
                      BoxShadow(
                        color: style.border.withValues(
                          alpha: isDark ? 0.34 : 0.24,
                        ),
                        blurRadius: 12,
                        offset: const Offset(0, 3),
                      ),
                    ]
                  : [
                      BoxShadow(
                        color: scheme.shadow.withValues(
                          alpha: isDark ? 0.28 : 0.10,
                        ),
                        blurRadius: 6,
                        offset: const Offset(0, 2),
                      ),
                    ],
            ),
            child: Center(
              child: AnimatedSwitcher(
                duration: duration,
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                child: Icon(
                  icon,
                  key: ValueKey(
                    'office-pin-glyph-${tone.name}-${icon.codePoint}',
                  ),
                  size: size * 0.50,
                  color: style.iconColor,
                ),
              ),
            ),
          ),
          if (style.dashed)
            Positioned.fill(
              child: IgnorePointer(
                child: CustomPaint(
                  key: const ValueKey('office-pin-dashed-border'),
                  painter: _DashedRRectPainter(
                    color: style.border,
                    radius: size * 0.30,
                    strokeWidth: highContrast ? 1.8 : 1.4,
                    dashLength: 4.5,
                    gapLength: 3.0,
                  ),
                ),
              ),
            ),
          Positioned(
            top: -6,
            right: -8,
            child: AnimatedSwitcher(
              duration: duration,
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeInCubic,
              child: hasBadge
                  ? Container(
                      key: ValueKey('office-pin-badge-$resolvedBadge'),
                      constraints: const BoxConstraints(
                        minWidth: 18,
                        minHeight: 18,
                        maxWidth: 84,
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: style.badgeBackground,
                        borderRadius: BorderRadius.circular(9),
                        border: Border.all(
                          color: scheme.surface.withValues(alpha: 0.90),
                          width: 1.2,
                        ),
                      ),
                      child: Center(
                        widthFactor: 1,
                        child: Text(
                          resolvedBadge,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: style.badgeForeground,
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                            height: 1.1,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    )
                  : const SizedBox.shrink(
                      key: ValueKey('office-pin-badge-none'),
                    ),
            ),
          ),
        ],
      ),
    );

    final labelPill = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 92),
      child: AnimatedContainer(
        duration: duration,
        curve: Curves.easeOutCubic,
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: scheme.surface.withValues(alpha: highContrast ? 1.0 : 0.86),
          borderRadius: BorderRadius.circular(7),
          border: highContrast
              ? Border.all(color: scheme.outline, width: 0.8)
              : null,
        ),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: TextStyle(
            color: style.labelColor,
            fontSize: 11,
            fontWeight: tone == OfficeTone.off
                ? FontWeight.w500
                : FontWeight.w600,
            height: 1.15,
          ),
        ),
      ),
    );

    final pinBody = Padding(
      padding: const EdgeInsets.fromLTRB(4, 6, 4, 2),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [tileCore, const SizedBox(height: 5), labelPill],
      ),
    );

    final interactive = onTap == null
        ? pinBody
        : Material(
            type: MaterialType.transparency,
            child: InkWell(
              onTap: onTap,
              borderRadius: BorderRadius.circular(14),
              splashColor: style.border.withValues(alpha: 0.16),
              highlightColor: style.border.withValues(alpha: 0.10),
              child: pinBody,
            ),
          );

    return Semantics(
      button: onTap != null,
      enabled: onTap != null,
      label: effectiveSemantics,
      child: ExcludeSemantics(child: interactive),
    );
  }

  _OfficePinStyle _resolveStyle({
    required OfficeTone tone,
    required ColorScheme scheme,
    required AppStatusColors status,
    required bool isDark,
    required bool highContrast,
  }) {
    final base = scheme.surfaceContainerHigh;
    return switch (tone) {
      OfficeTone.on => _OfficePinStyle(
        fill: highContrast
            ? status.warning
            : Color.alphaBlend(
                status.warning.withValues(alpha: isDark ? 0.28 : 0.22),
                base,
              ),
        border: highContrast
            ? scheme.onSurface
            : status.warning.withValues(alpha: isDark ? 0.90 : 0.80),
        iconColor: highContrast ? scheme.surface : status.warning,
        labelColor: scheme.onSurface,
        badgeBackground: scheme.primary,
        badgeForeground: scheme.onPrimary,
        glow: !highContrast,
        dashed: false,
      ),
      OfficeTone.off => _OfficePinStyle(
        fill: base,
        border: highContrast ? scheme.outline : scheme.outlineVariant,
        iconColor: scheme.onSurfaceVariant,
        labelColor: scheme.onSurfaceVariant,
        badgeBackground: scheme.secondary,
        badgeForeground: scheme.onSecondary,
        glow: false,
        dashed: false,
      ),
      OfficeTone.done => _OfficePinStyle(
        fill: highContrast
            ? status.success
            : Color.alphaBlend(
                status.success.withValues(alpha: isDark ? 0.24 : 0.18),
                base,
              ),
        border: highContrast
            ? scheme.onSurface
            : status.success.withValues(alpha: isDark ? 0.84 : 0.72),
        iconColor: highContrast ? scheme.surface : status.success,
        labelColor: scheme.onSurface,
        badgeBackground: status.success,
        badgeForeground: scheme.surface,
        glow: false,
        dashed: false,
      ),
      OfficeTone.failed => _OfficePinStyle(
        fill: highContrast
            ? scheme.error
            : Color.alphaBlend(
                scheme.error.withValues(alpha: isDark ? 0.26 : 0.16),
                base,
              ),
        border: highContrast
            ? scheme.onSurface
            : scheme.error.withValues(alpha: isDark ? 0.90 : 0.82),
        iconColor: highContrast ? scheme.onError : scheme.error,
        labelColor: scheme.onSurface,
        badgeBackground: scheme.error,
        badgeForeground: scheme.onError,
        glow: false,
        dashed: false,
      ),
      OfficeTone.blocked => _OfficePinStyle(
        fill: highContrast
            ? base
            : Color.alphaBlend(
                status.warning.withValues(alpha: isDark ? 0.16 : 0.12),
                base,
              ),
        border: highContrast ? scheme.onSurface : status.warning,
        iconColor: status.warning,
        labelColor: scheme.onSurface,
        badgeBackground: status.warning,
        badgeForeground: scheme.surface,
        glow: false,
        dashed: true,
      ),
    };
  }
}

class _OfficePinStyle {
  const _OfficePinStyle({
    required this.fill,
    required this.border,
    required this.iconColor,
    required this.labelColor,
    required this.badgeBackground,
    required this.badgeForeground,
    required this.glow,
    required this.dashed,
  });

  final Color fill;
  final Color border;
  final Color iconColor;
  final Color labelColor;
  final Color badgeBackground;
  final Color badgeForeground;
  final bool glow;
  final bool dashed;
}

class _DashedRRectPainter extends CustomPainter {
  const _DashedRRectPainter({
    required this.color,
    required this.radius,
    required this.strokeWidth,
    required this.dashLength,
    required this.gapLength,
  });

  final Color color;
  final double radius;
  final double strokeWidth;
  final double dashLength;
  final double gapLength;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = (Offset.zero & size).deflate(strokeWidth / 2);
    final path = Path()
      ..addRRect(RRect.fromRectAndRadius(rect, Radius.circular(radius)));
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..color = color;

    for (final metric in path.computeMetrics()) {
      double distance = 0;
      while (distance < metric.length) {
        final end = math.min(distance + dashLength, metric.length);
        canvas.drawPath(metric.extractPath(distance, end), paint);
        distance += dashLength + gapLength;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DashedRRectPainter old) =>
      old.color != color ||
      old.radius != radius ||
      old.strokeWidth != strokeWidth ||
      old.dashLength != dashLength ||
      old.gapLength != gapLength;
}
