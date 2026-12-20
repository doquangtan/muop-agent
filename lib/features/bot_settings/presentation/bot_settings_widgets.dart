import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';

/// Khung của một mục trong màn Cài đặt bot (Zalo Bot, Telegram Bot): tiêu đề, nút phụ, nội dung
class BotPanel extends StatelessWidget {
  const BotPanel({
    super.key,
    required this.title,
    required this.children,
    this.trailing,
  });

  final String title;
  final List<Widget> children;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(child: Text(title, style: textTheme.titleSmall)),
                ?trailing,
              ],
            ),
            const SizedBox(height: 8),
            ...children,
          ],
        ),
      ),
    );
  }
}

/// Nút có trạng thái bận: spinner và nhãn "Đang …" ngay khi bấm, nút bị khóa
class BotBusyButton extends StatelessWidget {
  const BotBusyButton({
    super.key,
    required this.busy,
    required this.busyLabel,
    required this.label,
    required this.onPressed,
    this.tonal = false,
  });

  final bool busy;
  final String busyLabel;
  final String label;
  final VoidCallback? onPressed;
  final bool tonal;

  @override
  Widget build(BuildContext context) {
    final content = AnimatedSwitcher(
      duration: const Duration(milliseconds: 180),
      child: busy
          ? Row(
              key: const ValueKey('busy'),
              mainAxisSize: MainAxisSize.min,
              children: [
                const ThrottledSpinner(size: 14, strokeWidth: 2),
                const SizedBox(width: 8),
                Text(busyLabel),
              ],
            )
          : Text(label, key: const ValueKey('idle')),
    );
    return tonal
        ? FilledButton.tonal(onPressed: busy ? null : onPressed, child: content)
        : FilledButton(onPressed: busy ? null : onPressed, child: content);
  }
}

class BotErrorView extends StatelessWidget {
  const BotErrorView({super.key, required this.message, required this.onRetry});

  final String message;
  final Future<void> Function() onRetry;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.cloud_off_rounded, size: 40, color: scheme.error),
            const SizedBox(height: 12),
            Text(message, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            OutlinedButton(onPressed: onRetry, child: const Text('Thử lại')),
          ],
        ),
      ),
    );
  }
}

/// Dòng "bot là ai" đầu panel Cấu hình bot (Zalo, Telegram): tên, chi tiết và nút làm mới.
/// Lấy từ `getMe` trên máy chủ. Trạng thái đổi tại chỗ có animation: đang lấy → có tên, chưa có (kèm nút lấy),
/// hoặc chưa có token. Cả vùng bị khóa khi [busy] (widget cũ còn nằm trong AnimatedSwitcher lúc chuyển).
class BotIdentityBlock extends StatelessWidget {
  const BotIdentityBlock({
    super.key,
    required this.keyPrefix,
    required this.hasToken,
    required this.refreshing,
    required this.name,
    required this.detail,
    required this.busy,
    required this.onRefresh,
  });

  /// Tiền tố của khóa widget (ví dụ `zalobot`, `telegram`) để test tìm đúng nút
  final String keyPrefix;
  final bool hasToken;

  /// Đang gọi `getMe`
  final bool refreshing;

  /// Tên bot; `null` khi chưa có thông tin bot
  final String? name;

  /// Dòng chi tiết dưới tên (tài khoản, ID)
  final String? detail;

  final bool busy;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final muted = textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    final VoidCallback? refresh = busy ? null : onRefresh;
    final Widget child;
    if (refreshing) {
      child = Row(
        key: ValueKey('$keyPrefix-bot-loading'),
        children: [
          const ThrottledSpinner(size: 16, strokeWidth: 2),
          const SizedBox(width: 10),
          Expanded(child: Text('Đang lấy thông tin bot…', style: muted)),
        ],
      );
    } else if (name != null) {
      child = Row(
        key: ValueKey('$keyPrefix-bot-info'),
        children: [
          Icon(Icons.smart_toy_outlined, color: scheme.primary),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  name!,
                  style: textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (detail != null && detail!.isNotEmpty)
                  Text(detail!, style: muted),
              ],
            ),
          ),
          IconButton(
            key: ValueKey('$keyPrefix-refresh-bot'),
            tooltip: 'Làm mới thông tin bot',
            icon: const Icon(Icons.refresh_rounded),
            onPressed: refresh,
          ),
        ],
      );
    } else if (hasToken) {
      child = Row(
        key: ValueKey('$keyPrefix-bot-missing'),
        children: [
          Expanded(child: Text('Chưa có thông tin bot.', style: muted)),
          TextButton(
            key: ValueKey('$keyPrefix-refresh-bot'),
            onPressed: refresh,
            child: const Text('Lấy thông tin bot'),
          ),
        ],
      );
    } else {
      child = Align(
        key: ValueKey('$keyPrefix-bot-empty'),
        alignment: Alignment.centerLeft,
        child: Text(
          'Nhập BOT_TOKEN rồi lưu cấu hình để xem bot là ai.',
          style: muted,
        ),
      );
    }
    return IgnorePointer(
      ignoring: busy,
      child: AnimatedSwitcher(
        duration: reduceMotionOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 180),
        child: child,
      ),
    );
  }
}
