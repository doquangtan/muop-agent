import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/chat/domain/outgoing_message.dart';
import 'package:muop_agent/features/chat/presentation/chat_image_thumbs.dart';

/// Bong bóng tin nhắn tạm (hiện khi đang gửi, đã gửi chờ đồng bộ, hoặc lỗi xác định).
///
/// Khi máy chủ xác nhận `accepted`, bong bóng vẫn được giữ bên phía người dùng ở trạng thái `sent`
/// cho tới khi nhận bước người dùng tương ứng trong lịch sử.
/// Trạng thái `pending`/`unknown` dùng [OutgoingStatusBanner] ở thanh trạng thái ngoài danh sách chat.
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
    final sent = message.status == OutgoingStatus.sent;
    final sentLabel = switch (message.delivery) {
      'steer' => 'Đã chèn vào lượt đang chạy',
      'followUp' => 'Đã xếp hàng chờ lượt xong',
      _ => 'Đã gửi',
    };
    final reduceMotion = reduceMotionOf(context);
    final imgCount = message.imageAttachmentCount;
    final fileCount = message.fileAttachmentCount;
    final text = message.text.isNotEmpty
        ? message.text
        : _emptyAttachmentSummary(imageCount: imgCount, fileCount: fileCount);
    final showAttachmentBadge =
        message.text.isNotEmpty && message.images.isNotEmpty;
    final badgeLabel = _attachmentBadgeLabel(
      imageCount: imgCount,
      fileCount: fileCount,
    );
    final badgeIcon = fileCount > 0 && imgCount == 0
        ? Icons.attach_file_rounded
        : Icons.image_outlined;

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
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (message.images.isNotEmpty) ...[
            ChatImageThumbs.outgoing(images: message.images),
            const SizedBox(height: 8),
          ],
          Text(
            text,
            style: TextStyle(
              fontSize: isMobile ? 13.5 : 14,
              height: 1.45,
              color: chatTheme.userBubbleText,
              fontWeight: FontWeight.w500,
            ),
          ),
          if (showAttachmentBadge) ...[
            const SizedBox(height: 6),
            Row(
              key: const Key('outgoing-image-count'),
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  badgeIcon,
                  size: 13,
                  color: chatTheme.userBubbleText.withValues(alpha: 0.8),
                ),
                const SizedBox(width: 4),
                Text(
                  badgeLabel,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: chatTheme.userBubbleText.withValues(alpha: 0.8),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );

    // Đang gửi thì mờ nhẹ; chuyển sang lỗi có animation (trừ khi bật giảm chuyển động).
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
                : sent
                ? _StatusRow(
                    key: const ValueKey('sent'),
                    children: [
                      Icon(
                        Icons.check_rounded,
                        size: 13,
                        color: scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        sentLabel,
                        style: TextStyle(
                          fontSize: 12,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  )
                : _StatusRow(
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
                  ),
          ),
        ],
      ),
    );
  }

  static String _emptyAttachmentSummary({
    required int imageCount,
    required int fileCount,
  }) {
    if (imageCount > 0 && fileCount > 0) {
      return '$imageCount ảnh, $fileCount tệp đính kèm';
    }
    if (fileCount > 0) return 'Tệp đính kèm ($fileCount)';
    return 'Ảnh đính kèm ($imageCount)';
  }

  static String _attachmentBadgeLabel({
    required int imageCount,
    required int fileCount,
  }) {
    if (imageCount > 0 && fileCount > 0) {
      return '$imageCount ảnh, $fileCount tệp đính kèm';
    }
    if (fileCount > 0) return '$fileCount tệp đính kèm';
    return '$imageCount ảnh đính kèm';
  }
}

/// Thanh trạng thái tại chỗ cho các trường hợp tách khỏi danh sách bong bóng chat:
/// đang chờ ID tin đầu (`accepted` chưa có room), `pending`, hoặc `unknown` sau timeout/mất ACK.
class OutgoingStatusBanner extends StatelessWidget {
  const OutgoingStatusBanner({
    super.key,
    required this.label,
    this.checking = false,
    this.onRecheck,
  });

  final String label;
  final bool checking;
  final VoidCallback? onRecheck;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final reduceMotion = reduceMotionOf(context);
    return AnimatedSize(
      duration: reduceMotion
          ? Duration.zero
          : const Duration(milliseconds: 200),
      curve: Curves.easeOutCubic,
      child: Container(
        key: const Key('outgoing-status-banner'),
        margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: scheme.outlineVariant, width: 0.8),
        ),
        child: Row(
          children: [
            AnimatedSwitcher(
              duration: reduceMotion
                  ? Duration.zero
                  : const Duration(milliseconds: 180),
              child: checking
                  ? ThrottledSpinner(
                      key: const ValueKey('checking'),
                      size: 14,
                      strokeWidth: 2,
                      color: scheme.primary,
                    )
                  : Icon(
                      Icons.info_outline_rounded,
                      key: const ValueKey('idle'),
                      size: 16,
                      color: scheme.onSurfaceVariant,
                    ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                label,
                style: TextStyle(fontSize: 12.5, color: scheme.onSurface),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (onRecheck != null) ...[
              const SizedBox(width: 8),
              TextButton(
                key: const Key('outgoing-recheck'),
                onPressed: checking ? null : onRecheck,
                child: const Text('Kiểm tra lại'),
              ),
            ],
          ],
        ),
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
