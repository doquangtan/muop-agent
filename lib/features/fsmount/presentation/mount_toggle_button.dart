import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/fsmount/domain/fsmount_entities.dart';

/// Icon bật/tắt mount của một project trên hàng project ở sidebar.
///
/// Trạng thái đổi theo dữ liệu máy chủ (không đổi lạc quan). Khi đang gửi lệnh thì hiện spinner và khóa
/// nút. Chuyển trạng thái đổi tại chỗ (`AnimatedSwitcher`), không làm hàng project nhảy chỗ.
class MountToggleButton extends StatelessWidget {
  const MountToggleButton({
    super.key,
    required this.state,
    required this.onPressed,
    this.busy = false,
    this.enabled = true,
    this.disabledReason = '',
  });

  final MountState state;
  final VoidCallback onPressed;

  /// Đang gửi lệnh mount / gỡ (khóa nút, hiện spinner)
  final bool busy;

  /// false khi không thao tác được (ví dụ máy phụ chưa kết nối); lý do hiện ở [disabledReason]
  final bool enabled;
  final String disabledReason;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final (icon, color, tooltip) = switch (state) {
      MountState.unmounted => (
        Icons.cloud_off_outlined,
        scheme.onSurfaceVariant,
        'Mount project này (chưa gắn)',
      ),
      MountState.mounted => (
        Icons.cloud_done_outlined,
        status.success,
        'Đang mount. Bấm để gỡ mount',
      ),
      MountState.disconnected => (
        Icons.cloud_sync_outlined,
        status.warning,
        'Máy gốc mất kết nối. Bấm để gỡ mount',
      ),
    };
    final canTap = enabled && !busy;
    final shownTooltip = !enabled && disabledReason.isNotEmpty
        ? disabledReason
        : busy
        ? 'Đang xử lý…'
        : tooltip;
    final key = busy ? 'busy' : state.name;
    return Semantics(
      button: true,
      enabled: canTap,
      label: shownTooltip,
      child: IconButton(
        key: const Key('mount-toggle'),
        tooltip: shownTooltip,
        visualDensity: VisualDensity.compact,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints.tightFor(width: 28, height: 28),
        onPressed: canTap ? onPressed : null,
        icon: AnimatedSwitcher(
          duration: const Duration(milliseconds: 180),
          child: KeyedSubtree(
            key: ValueKey(key),
            child: busy
                ? ThrottledSpinner(size: 14, color: scheme.primary)
                : Icon(icon, size: 16, color: canTap ? color : scheme.outline),
          ),
        ),
      ),
    );
  }
}
