import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/widgets/throttled_spinner.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/interactions/domain/interaction_entities.dart';

/// Tên hiển thị của provider trong thông báo
String retryProviderLabel(String provider) {
  if (provider == 'agy') return 'agy';
  if (provider.startsWith('claude')) return 'Claude';
  return provider.isEmpty ? 'Agent' : provider;
}

/// Thẻ quyết định gửi lại nằm trong thanh ghim của khung chat (cùng chỗ với banner duyệt plan).
/// Không mở hộp thoại: người dùng chọn ngay trên thẻ. Thẻ ẩn khi quyết định được xử lý
/// (server phát `retry:decision:update` và danh sách không còn mục này).
class RetryDecisionCard extends StatefulWidget {
  const RetryDecisionCard({
    super.key,
    required this.decision,
    required this.onConfirm,
    required this.onDismiss,
    this.busy = false,
  });

  final RetryDecision decision;

  /// Hẹn gửi lại; [autoRetry] = bật tự động cho các lần sau
  final Future<void> Function(bool autoRetry) onConfirm;

  /// Bỏ qua quyết định
  final Future<void> Function() onDismiss;

  /// Đang gửi yêu cầu hẹn gửi lại / bỏ qua lên máy chủ (do nơi gọi quản lý)
  final bool busy;

  @override
  State<RetryDecisionCard> createState() => _RetryDecisionCardState();
}

class _RetryDecisionCardState extends State<RetryDecisionCard> {
  bool _autoRetry = false;
  bool _busy = false;

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final warning = context.status.warning;
    final decision = widget.decision;
    final provider = retryProviderLabel(decision.provider);
    // Đã dùng hết số lần tự gửi lại (auto retry bật nhưng không còn lượt)
    final exhausted = decision.attempt > decision.maxAttempts;

    final String title = exhausted
        ? '$provider vẫn báo giới hạn sau ${decision.maxAttempts} lần tự gửi lại'
        : '$provider đang báo hết quota';
    final String detail = exhausted
        ? 'Đã tự thử ${decision.maxAttempts}/${decision.maxAttempts} lần. Hẹn gửi lại thêm lần nữa?'
        : 'Hẹn gửi lại tin nhắn này khi quota được cấp lại? (lần thử ${decision.attempt}/${decision.maxAttempts})';

    // Material là nền cho ListTile (checkbox) vẽ hiệu ứng; không đặt màu nền bằng DecoratedBox
    return Material(
      key: const Key('retry-decision-card'),
      color: scheme.surfaceContainerHighest.withAlpha(220),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: warning.withAlpha(140), width: 0.9),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 10, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Icon(
                    Icons.hourglass_top_rounded,
                    size: 18,
                    color: warning,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: scheme.onSurface,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        detail,
                        style: textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      if (decision.reason.isNotEmpty)
                        Text(
                          decision.reason,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            CheckboxListTile(
              key: const Key('retry-decision-auto'),
              dense: true,
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: _autoRetry,
              title: Text(
                'Lần sau tự động hẹn gửi lại',
                style: textTheme.bodySmall,
              ),
              onChanged: _busy
                  ? null
                  : (v) => setState(() => _autoRetry = v ?? false),
            ),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 6,
              runSpacing: 4,
              children: [
                TextButton(
                  key: const Key('retry-decision-skip'),
                  onPressed: _busy || widget.busy
                      ? null
                      : () => _run(widget.onDismiss),
                  child: const Text('Bỏ qua'),
                ),
                FilledButton(
                  key: const Key('retry-decision-confirm'),
                  onPressed: _busy || widget.busy
                      ? null
                      : () => _run(() => widget.onConfirm(_autoRetry)),
                  child: AnimatedSwitcher(
                    duration: const Duration(milliseconds: 200),
                    child: widget.busy
                        ? const Row(
                            key: ValueKey('busy'),
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              ThrottledSpinner(size: 14, strokeWidth: 2),
                              SizedBox(width: 6),
                              Text('Đang hẹn…'),
                            ],
                          )
                        : const Text('Hẹn gửi lại', key: ValueKey('label')),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
