import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/chat/domain/outgoing_message.dart';

/// Bong bóng tin nhắn vừa gửi (hiện ngay trên khung chat).
///
/// Trạng thái: đang gửi (animation), đã gửi (giữ nguyên, không có chữ trạng thái), lỗi (thử lại / huỷ).
class OutgoingMessageBubble extends StatelessWidget {
  const OutgoingMessageBubble({
    super.key,
    required this.message,
    required this.isMobile,
    required this.onRetry,
    required this.onCancel,
  });

  final OutgoingMessage message;
  final bool isMobile;
  final VoidCallback onRetry;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final chatTheme = context.chatTheme;
    final scheme = context.scheme;
    final failed = message.status == OutgoingStatus.failed;
    final sending = message.status == OutgoingStatus.sending;
    final reduceMotion = reduceMotionOf(context);
    final text = message.text.isNotEmpty
        ? message.text
        : 'Ảnh đính kèm (${message.imageCount})';

    final bubble = Container(
      key: const Key('outgoing-user-bubble'),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: chatTheme.userBubbleGradient,
        ),
        borderRadius: const BorderRadius.only(
          topLeft: Radius.circular(18),
          topRight: Radius.circular(18),
          bottomLeft: Radius.circular(18),
          bottomRight: Radius.circular(4),
        ),
        border: Border.all(
          color: failed ? scheme.error : chatTheme.userBubbleBorder,
          width: failed ? 1.2 : 0.85,
        ),
      ),
      padding: EdgeInsets.symmetric(
        horizontal: isMobile ? 14 : 18,
        vertical: isMobile ? 10 : 12,
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: isMobile ? 13.5 : 14,
          height: 1.45,
          color: chatTheme.userBubbleText,
          fontWeight: FontWeight.w500,
        ),
      ),
    );

    // Đang gửi thì mờ nhẹ; chuyển sang đã gửi/lỗi có animation (trừ khi bật giảm chuyển động)
    final body = AnimatedOpacity(
      duration: reduceMotion
          ? Duration.zero
          : const Duration(milliseconds: 220),
      opacity: sending ? 0.72 : 1,
      child: bubble,
    );

    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          Align(
            alignment: Alignment.centerRight,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: isMobile ? 320 : 660),
              child: body,
            ),
          ),
          AnimatedSwitcher(
            duration: reduceMotion
                ? Duration.zero
                : const Duration(milliseconds: 200),
            child: sending
                ? _StatusRow(
                    key: const ValueKey('sending'),
                    children: [
                      ThrottledSpinner(
                        size: 12,
                        strokeWidth: 2,
                        color: scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        'Đang gửi…',
                        style: TextStyle(
                          fontSize: 12,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  )
                : failed
                ? _StatusRow(
                    key: const ValueKey('failed'),
                    children: [
                      Icon(
                        Icons.error_outline_rounded,
                        size: 15,
                        color: scheme.error,
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          message.error.isNotEmpty
                              ? 'Chưa gửi được: ${message.error}'
                              : 'Chưa gửi được',
                          style: TextStyle(fontSize: 12, color: scheme.error),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 8),
                      TextButton(
                        key: const Key('outgoing-retry'),
                        onPressed: onRetry,
                        child: const Text('Thử lại'),
                      ),
                      TextButton(
                        key: const Key('outgoing-cancel'),
                        onPressed: onCancel,
                        child: const Text('Huỷ'),
                      ),
                    ],
                  )
                : message.delivery.isNotEmpty
                ? _StatusRow(
                    key: ValueKey('delivery-${message.delivery}'),
                    children: [
                      Icon(
                        message.delivery == 'steer'
                            ? Icons.subdirectory_arrow_left_rounded
                            : Icons.schedule_rounded,
                        size: 15,
                        color: scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          message.delivery == 'steer'
                              ? 'Đã chèn vào lượt đang chạy'
                              : 'Đã xếp hàng, sẽ gửi khi lượt hiện tại xong',
                          key: const Key('outgoing-delivery-label'),
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.onSurfaceVariant,
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  )
                : const SizedBox.shrink(key: ValueKey('sent')),
          ),
        ],
      ),
    );
  }
}

class _StatusRow extends StatelessWidget {
  const _StatusRow({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 2, right: 4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.end,
        children: children,
      ),
    );
  }
}
