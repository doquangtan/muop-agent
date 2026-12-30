import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/perf/frame_governor.dart';
import 'package:muop_agent/core/perf/perf_runtime.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/liquid_glass.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';

/// Lớp phủ HUD 4 góc cho chế độ xem Văn phòng 2.5D:
/// - Trên-trái: tiến độ `'x/y'`, số đang chạy, nhãn trạng thái kế hoạch (và
///   dòng `'Đang …'` khi [busy]).
/// - Trên-phải: chip Chế độ nhẹ, nút lọc và chip `'Chat đang khoá'` khi
///   [locked] = `true`.
/// - Dưới-trái: nút chuyển về **Đồ thị** ([onShowGraph]).
/// - Dưới-phải: nút mở **Nhật ký sự kiện** ([onShowEvents]).
///
/// Bề mặt kính tuân thủ mục 8.13: tint đục + viền hairline + bóng mềm,
/// KHÔNG dùng bất kỳ hiệu ứng làm mờ nền nào.
class OfficeHud extends StatelessWidget {
  const OfficeHud({
    super.key,
    required this.done,
    required this.total,
    required this.running,
    required this.planStatusLabel,
    required this.locked,
    this.onShowGraph,
    this.onShowEvents,
    this.onFilter,
    this.busy = false,
    this.busyLabel,
    this.filterActive = false,
    this.padding = const EdgeInsets.all(12),
    this.preferenceOverride,
    this.onPreferenceChanged,
    this.tierOverride,
  });

  final int done;
  final int total;
  final int running;
  final String planStatusLabel;
  final bool locked;
  final VoidCallback? onShowGraph;
  final VoidCallback? onShowEvents;
  final VoidCallback? onFilter;

  /// Khi `true`, khoá các nút hành động và hiển thị `'Đang …'` tại chỗ.
  final bool busy;

  /// Nhãn bận tuỳ chỉnh (mặc định `'Đang xử lý…'`).
  final String? busyLabel;
  final bool filterActive;
  final EdgeInsetsGeometry padding;

  /// Tuỳ chọn chế độ hiệu năng ghi đè cho kiểm thử (bỏ trống sẽ nghe [PerfRuntime]).
  final PerfPreference? preferenceOverride;

  /// Callback ghi đè khi bấm chip Chế độ nhẹ (bỏ trống sẽ gọi [PerfRuntime.setPreference]).
  final ValueChanged<PerfPreference>? onPreferenceChanged;

  /// Mức hiệu năng hiện tại ghi đè cho kiểm thử (bỏ trống sẽ nghe [PerfRuntime.tier]).
  final PerfTier? tierOverride;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final reduceMotion = reduceMotionOf(context);
    final duration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 200);
    final effectiveStatus = planStatusLabel.trim().isEmpty
        ? 'Chưa rõ trạng thái'
        : planStatusLabel.trim();
    final effectiveBusyLabel =
        (busyLabel != null && busyLabel!.trim().isNotEmpty)
        ? busyLabel!.trim()
        : 'Đang xử lý…';

    return SafeArea(
      child: Padding(
        padding: padding,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final compact = constraints.maxWidth < 460;
            return Column(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Hàng trên: trên-trái (tiến độ) + trên-phải (lọc + khoá chat).
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Flexible(
                      flex: compact ? 11 : 10,
                      child: Align(
                        alignment: Alignment.topLeft,
                        child: _buildTopLeft(
                          context: context,
                          scheme: scheme,
                          status: status,
                          duration: duration,
                          effectiveStatus: effectiveStatus,
                          effectiveBusyLabel: effectiveBusyLabel,
                          compact: compact,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      flex: compact ? 10 : 12,
                      child: Align(
                        alignment: Alignment.topRight,
                        child: _buildTopRight(
                          context: context,
                          scheme: scheme,
                          status: status,
                          isDark: isDark,
                          duration: duration,
                          compact: compact,
                        ),
                      ),
                    ),
                  ],
                ),
                // Khoảng giữa trong suốt cho thao tác pan/zoom cảnh phía dưới.
                const Expanded(child: SizedBox.shrink()),
                // Hàng dưới: dưới-trái (Đồ thị) + dưới-phải (Nhật ký sự kiện).
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Flexible(
                      child: Align(
                        alignment: Alignment.bottomLeft,
                        child: _buildActionPill(
                          context: context,
                          buttonKey: const ValueKey('office-hud-graph-button'),
                          icon: Icons.hub_outlined,
                          label: 'Đồ thị',
                          semanticsLabel: busy
                              ? 'Chuyển về Đồ thị, $effectiveBusyLabel'
                              : 'Chuyển về Đồ thị',
                          onTap: onShowGraph,
                          compact: compact,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Align(
                        alignment: Alignment.bottomRight,
                        child: _buildActionPill(
                          context: context,
                          buttonKey: const ValueKey('office-hud-events-button'),
                          icon: Icons.history_outlined,
                          label: 'Nhật ký sự kiện',
                          semanticsLabel: busy
                              ? 'Mở Nhật ký sự kiện, $effectiveBusyLabel'
                              : 'Mở Nhật ký sự kiện',
                          onTap: onShowEvents,
                          compact: compact,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildTopLeft({
    required BuildContext context,
    required ColorScheme scheme,
    required AppStatusColors status,
    required Duration duration,
    required String effectiveStatus,
    required String effectiveBusyLabel,
    required bool compact,
  }) {
    final runningColor = running > 0 ? status.warning : scheme.outline;
    final progressSemantics =
        'Tiến độ $done trên $total, $running đang chạy, $effectiveStatus'
        '${busy ? ', $effectiveBusyLabel' : ''}';

    return Semantics(
      label: progressSemantics,
      child: ExcludeSemantics(
        child: officeGlassSurface(
          context,
          key: const ValueKey('office-hud-top-left'),
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 10 : 12,
            vertical: compact ? 7 : 9,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 6,
                runSpacing: 2,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '$done/$total',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: scheme.onSurface,
                      fontSize: compact ? 14 : 15,
                      fontWeight: FontWeight.w700,
                      height: 1.15,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: runningColor,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '$running đang chạy',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: scheme.onSurfaceVariant,
                          fontSize: compact ? 11 : 12,
                          fontWeight: FontWeight.w600,
                          height: 1.15,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 3),
              Text(
                effectiveStatus,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: scheme.onSurfaceVariant,
                  fontSize: compact ? 11 : 12,
                  fontWeight: FontWeight.w500,
                  height: 1.15,
                ),
              ),
              _maybeAnimatedSize(
                duration: duration,
                alignment: Alignment.topLeft,
                child: AnimatedSwitcher(
                  duration: duration,
                  child: busy
                      ? Padding(
                          key: const ValueKey('office-hud-busy-indicator'),
                          padding: const EdgeInsets.only(top: 5),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              ThrottledSpinner(
                                size: 12,
                                strokeWidth: 1.8,
                                color: scheme.primary,
                              ),
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
                                  effectiveBusyLabel,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: scheme.primary,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    height: 1.15,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        )
                      : const SizedBox.shrink(
                          key: ValueKey('office-hud-busy-idle'),
                        ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTopRight({
    required BuildContext context,
    required ColorScheme scheme,
    required AppStatusColors status,
    required bool isDark,
    required Duration duration,
    required bool compact,
  }) {
    final filterTint = filterActive
        ? Color.alphaBlend(
            scheme.primary.withValues(alpha: isDark ? 0.24 : 0.16),
            scheme.surfaceContainerHigh,
          ).withValues(alpha: kGlassTintOpacity)
        : null;
    final filterBorder = filterActive
        ? scheme.primary.withValues(alpha: 0.85)
        : null;

    return Wrap(
      key: const ValueKey('office-hud-top-right'),
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 6,
      runSpacing: 6,
      children: [
        _buildLightModeChipSlot(
          context: context,
          scheme: scheme,
          status: status,
          isDark: isDark,
          duration: duration,
          compact: compact,
        ),
        _buildActionPill(
          context: context,
          buttonKey: const ValueKey('office-hud-filter-button'),
          icon: filterActive
              ? Icons.filter_alt_rounded
              : Icons.filter_alt_outlined,
          label: 'Lọc',
          semanticsLabel: busy
              ? 'Lọc, đang xử lý'
              : (filterActive ? 'Lọc đang bật' : 'Lọc'),
          onTap: onFilter,
          compact: compact,
          tintOverride: filterTint,
          borderOverride: filterBorder,
          accentColor: filterActive ? scheme.primary : null,
        ),
        _maybeAnimatedSize(
          duration: duration,
          alignment: Alignment.centerRight,
          child: AnimatedSwitcher(
            duration: duration,
            switchInCurve: Curves.easeOutCubic,
            switchOutCurve: Curves.easeInCubic,
            child: locked
                ? Semantics(
                    key: const ValueKey('office-hud-lock-chip'),
                    label: 'Chat đang khoá',
                    child: ExcludeSemantics(
                      child: officeGlassSurface(
                        context,
                        padding: EdgeInsets.symmetric(
                          horizontal: compact ? 8 : 10,
                          vertical: compact ? 6 : 7,
                        ),
                        tintOverride: Color.alphaBlend(
                          status.warning.withValues(
                            alpha: isDark ? 0.22 : 0.16,
                          ),
                          scheme.surfaceContainerHigh,
                        ).withValues(alpha: kGlassTintOpacity),
                        borderOverride: status.warning.withValues(alpha: 0.82),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.lock_outline_rounded,
                              size: 14,
                              color: status.warning,
                            ),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                'Chat đang khoá',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: scheme.onSurface,
                                  fontSize: compact ? 11 : 12,
                                  fontWeight: FontWeight.w600,
                                  height: 1.15,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  )
                : const SizedBox.shrink(
                    key: ValueKey('office-hud-lock-hidden'),
                  ),
          ),
        ),
      ],
    );
  }

  Widget _buildLightModeChipSlot({
    required BuildContext context,
    required ColorScheme scheme,
    required AppStatusColors status,
    required bool isDark,
    required Duration duration,
    required bool compact,
  }) {
    if (preferenceOverride != null && tierOverride != null) {
      return _buildLightModeChip(
        context: context,
        scheme: scheme,
        status: status,
        isDark: isDark,
        duration: duration,
        compact: compact,
        preference: preferenceOverride!,
        tier: tierOverride!,
      );
    }
    return ValueListenableBuilder<PerfPreference>(
      valueListenable: PerfRuntime.instance.preference,
      builder: (context, runtimePref, _) {
        return ValueListenableBuilder<PerfTier>(
          valueListenable: PerfRuntime.instance.tier,
          builder: (context, runtimeTier, _) {
            return _buildLightModeChip(
              context: context,
              scheme: scheme,
              status: status,
              isDark: isDark,
              duration: duration,
              compact: compact,
              preference: preferenceOverride ?? runtimePref,
              tier: tierOverride ?? runtimeTier,
            );
          },
        );
      },
    );
  }

  Widget _buildLightModeChip({
    required BuildContext context,
    required ColorScheme scheme,
    required AppStatusColors status,
    required bool isDark,
    required Duration duration,
    required bool compact,
    required PerfPreference preference,
    required PerfTier tier,
  }) {
    final highContrast = MediaQuery.highContrastOf(context);
    final isLight = preference == PerfPreference.light;
    final isAutoDowngraded = !isLight && tier != PerfTier.high;
    final enabled = !busy;

    final String label;
    final String stateKey;
    final String semanticsLabel;
    if (isLight) {
      label = 'Nhẹ';
      stateKey = 'light';
      semanticsLabel = busy
          ? 'Chế độ nhẹ: Nhẹ, đang xử lý'
          : 'Chế độ nhẹ: Nhẹ, chạm để chuyển sang Tự động';
    } else if (isAutoDowngraded) {
      label = 'Tự động · nhẹ';
      stateKey = 'auto-light';
      semanticsLabel = busy
          ? 'Chế độ nhẹ: Tự động, đang hạ nhẹ, đang xử lý'
          : 'Chế độ nhẹ: Tự động, đang hạ nhẹ, chạm để bật Chế độ nhẹ';
    } else {
      label = 'Tự động';
      stateKey = 'auto';
      semanticsLabel = busy
          ? 'Chế độ nhẹ: Tự động, đang xử lý'
          : 'Chế độ nhẹ: Tự động, chạm để bật Chế độ nhẹ';
    }

    final tintAlpha = highContrast ? 1.0 : kGlassTintOpacity;
    final Color? tintOverride;
    final Color? borderOverride;
    final Color? iconAccent;
    if (isLight) {
      tintOverride = Color.alphaBlend(
        scheme.primary.withValues(alpha: isDark ? 0.24 : 0.16),
        scheme.surfaceContainerHigh,
      ).withValues(alpha: tintAlpha);
      borderOverride = scheme.primary.withValues(alpha: 0.85);
      iconAccent = scheme.primary;
    } else if (isAutoDowngraded) {
      tintOverride = Color.alphaBlend(
        status.warning.withValues(alpha: isDark ? 0.18 : 0.12),
        scheme.surfaceContainerHigh,
      ).withValues(alpha: tintAlpha);
      borderOverride = status.warning.withValues(alpha: 0.78);
      iconAccent = status.warning;
    } else {
      tintOverride = null;
      borderOverride = null;
      iconAccent = null;
    }

    final iconColor = enabled
        ? (iconAccent ?? scheme.onSurface)
        : scheme.onSurfaceVariant.withValues(alpha: 0.65);
    final textColor = enabled
        ? (isLight ? scheme.primary : scheme.onSurface)
        : scheme.onSurfaceVariant.withValues(alpha: 0.65);

    void handleTap() {
      final next = isLight ? PerfPreference.auto : PerfPreference.light;
      if (onPreferenceChanged != null) {
        onPreferenceChanged!(next);
      } else {
        PerfRuntime.instance.setPreference(next);
      }
    }

    return Semantics(
      button: true,
      enabled: enabled,
      toggled: isLight,
      label: semanticsLabel,
      child: ExcludeSemantics(
        child: officeGlassSurface(
          context,
          padding: EdgeInsets.zero,
          tintOverride: tintOverride,
          borderOverride: borderOverride,
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              key: const ValueKey('office-hud-light-mode'),
              onTap: enabled ? handleTap : null,
              borderRadius: BorderRadius.circular(14),
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: compact ? 8 : 10,
                  vertical: compact ? 7 : 9,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      isLight ? Icons.bolt_rounded : Icons.bolt_outlined,
                      size: compact ? 14 : 15,
                      color: iconColor,
                    ),
                    if (isAutoDowngraded) ...[
                      const SizedBox(width: 3),
                      Container(
                        key: const ValueKey('office-hud-light-mode-auto-dot'),
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: enabled
                              ? status.warning
                              : scheme.onSurfaceVariant.withValues(alpha: 0.65),
                          shape: BoxShape.circle,
                        ),
                      ),
                    ],
                    const SizedBox(width: 4),
                    Flexible(
                      child: _maybeAnimatedSize(
                        duration: duration,
                        child: AnimatedSwitcher(
                          duration: duration,
                          switchInCurve: Curves.easeOutCubic,
                          switchOutCurve: Curves.easeInCubic,
                          child: Text(
                            label,
                            key: ValueKey('office-hud-light-mode-$stateKey'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: textColor,
                              fontSize: compact ? 11 : 12,
                              fontWeight: FontWeight.w600,
                              height: 1.15,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Khi giảm chuyển động (duration = 0) thì không bọc AnimatedSize: kích thước
  /// đổi ngay, tránh tự đánh dấu layout lại ngay trong lúc đang layout.
  Widget _maybeAnimatedSize({
    required Duration duration,
    required Widget child,
    AlignmentGeometry alignment = Alignment.center,
  }) {
    if (duration == Duration.zero) return child;
    return AnimatedSize(
      duration: duration,
      curve: Curves.easeOutCubic,
      alignment: alignment,
      child: child,
    );
  }

  Widget _buildActionPill({
    required BuildContext context,
    required Key buttonKey,
    required IconData icon,
    required String label,
    required String semanticsLabel,
    required VoidCallback? onTap,
    required bool compact,
    Color? tintOverride,
    Color? borderOverride,
    Color? accentColor,
  }) {
    return OfficeActionPill(
      buttonKey: buttonKey,
      icon: icon,
      label: label,
      semanticsLabel: semanticsLabel,
      onTap: busy ? null : onTap,
      compact: compact,
      tintOverride: tintOverride,
      borderOverride: borderOverride,
      accentColor: accentColor,
    );
  }
}

/// Bề mặt kính (không làm mờ nền) dùng chung cho HUD Văn phòng và các nút nổi.
Widget officeGlassSurface(
  BuildContext context, {
  Key? key,
  required Widget child,
  EdgeInsetsGeometry padding = const EdgeInsets.symmetric(
    horizontal: 12,
    vertical: 8,
  ),
  Color? tintOverride,
  Color? borderOverride,
}) {
  final scheme = context.scheme;
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final highContrast = MediaQuery.highContrastOf(context);
  final fill =
      tintOverride ??
      scheme.surfaceContainerHigh.withValues(
        alpha: highContrast ? 1.0 : kGlassTintOpacity,
      );
  final border =
      borderOverride ??
      (highContrast
          ? scheme.outline
          : scheme.outlineVariant.withValues(alpha: isDark ? 0.90 : 0.78));
  final shadowColor = scheme.shadow.withValues(alpha: isDark ? 0.30 : 0.12);

  return LiquidGlassContainer(
    key: key,
    borderRadius: BorderRadius.circular(14),
    fillColor: fill,
    borderColor: border,
    borderWidth: highContrast ? 1.4 : 1.0,
    padding: padding,
    boxShadow: [
      BoxShadow(color: shadowColor, blurRadius: 12, offset: const Offset(0, 4)),
    ],
    child: child,
  );
}

/// Nút dạng viên thuốc kính của HUD Văn phòng (biểu tượng + nhãn). Dùng chung
/// cho nút "Đồ thị" trong Văn phòng và nút "Văn phòng" trong đồ thị PM.
class OfficeActionPill extends StatelessWidget {
  const OfficeActionPill({
    super.key,
    required this.buttonKey,
    required this.icon,
    required this.label,
    required this.semanticsLabel,
    required this.onTap,
    this.compact = false,
    this.tintOverride,
    this.borderOverride,
    this.accentColor,
  });

  final Key buttonKey;
  final IconData icon;
  final String label;
  final String semanticsLabel;

  /// `null` nghĩa là khóa nút.
  final VoidCallback? onTap;
  final bool compact;
  final Color? tintOverride;
  final Color? borderOverride;
  final Color? accentColor;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final enabled = onTap != null;
    final foreground = enabled
        ? (accentColor ?? scheme.onSurface)
        : scheme.onSurfaceVariant.withValues(alpha: 0.65);

    return Semantics(
      button: true,
      enabled: enabled,
      label: semanticsLabel,
      child: ExcludeSemantics(
        child: officeGlassSurface(
          context,
          padding: EdgeInsets.zero,
          tintOverride: tintOverride,
          borderOverride: borderOverride,
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              key: buttonKey,
              onTap: onTap,
              borderRadius: BorderRadius.circular(14),
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: compact ? 10 : 12,
                  vertical: compact ? 7 : 9,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(icon, size: compact ? 15 : 16, color: foreground),
                    const SizedBox(width: 5),
                    Flexible(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: foreground,
                          fontSize: compact ? 12 : 13,
                          fontWeight: FontWeight.w600,
                          height: 1.15,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
