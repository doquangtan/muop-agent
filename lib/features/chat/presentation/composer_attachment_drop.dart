import 'dart:async';

import 'package:cross_file/cross_file.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';

/// Vùng nhận kéo thả tệp và ảnh cho khung chat.
///
/// Bọc toàn bộ vùng canvas/composer bằng [DropTarget]; khi kéo tệp vào sẽ hiển thị
/// lớp phủ tại chỗ `'Thả tệp để đính kèm'` (hoặc lý do khóa khi khung chat đang khóa),
/// tôn trọng [reduceMotionOf] và không dùng blur.
class ComposerAttachmentDrop extends StatefulWidget {
  const ComposerAttachmentDrop({
    super.key,
    required this.child,
    required this.onDropFiles,
    this.enabled = true,
    this.blockedReason,
  });

  final Widget child;
  final FutureOr<void> Function(List<XFile> files) onDropFiles;
  final bool enabled;
  final String? blockedReason;

  @override
  State<ComposerAttachmentDrop> createState() => _ComposerAttachmentDropState();
}

class _ComposerAttachmentDropState extends State<ComposerAttachmentDrop> {
  bool _isDragging = false;

  @override
  void didUpdateWidget(covariant ComposerAttachmentDrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled && _isDragging) {
      _isDragging = false;
    }
  }

  void _setDragging(bool dragging) {
    if (!mounted || _isDragging == dragging) return;
    setState(() => _isDragging = dragging);
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = reduceMotionOf(context);
    final duration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 160);

    return DropTarget(
      enable: widget.enabled,
      onDragEntered: (_) => _setDragging(true),
      onDragExited: (_) => _setDragging(false),
      onDragDone: (details) {
        _setDragging(false);
        widget.onDropFiles(details.files);
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          widget.child,
          Positioned.fill(
            child: IgnorePointer(
              ignoring: !_isDragging,
              child: AnimatedSwitcher(
                duration: duration,
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                transitionBuilder: (child, animation) => reduceMotion
                    ? child
                    : FadeTransition(opacity: animation, child: child),
                child: _isDragging
                    ? _ComposerDropOverlay(
                        key: const Key('composer-drop-overlay'),
                        blockedReason: widget.blockedReason,
                      )
                    : const SizedBox.shrink(key: ValueKey('drop-idle')),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ComposerDropOverlay extends StatelessWidget {
  const _ComposerDropOverlay({super.key, this.blockedReason});

  final String? blockedReason;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final highContrast = MediaQuery.highContrastOf(context);
    final textTheme = Theme.of(context).textTheme;
    final blocked = blockedReason?.trim() ?? '';
    final isBlocked = blocked.isNotEmpty;
    final accent = isBlocked ? scheme.error : scheme.primary;

    return ColoredBox(
      color: scheme.surface.withValues(alpha: highContrast ? 0.92 : 0.78),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                  color: highContrast ? accent : accent.withValues(alpha: 0.7),
                  width: highContrast ? 2.0 : 1.5,
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: accent.withValues(
                        alpha: highContrast ? 0.24 : 0.14,
                      ),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      isBlocked
                          ? Icons.lock_outline_rounded
                          : Icons.file_upload_outlined,
                      size: 24,
                      color: accent,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    isBlocked
                        ? 'Không thể đính kèm lúc này'
                        : 'Thả tệp để đính kèm',
                    textAlign: TextAlign.center,
                    style: textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: scheme.onSurface,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    isBlocked
                        ? blocked
                        : 'Tối đa $kMaxChatAttachments tệp ($kMaxChatImages ảnh), mỗi tệp ≤ 20 MB',
                    textAlign: TextAlign.center,
                    style: textTheme.bodySmall?.copyWith(
                      color: isBlocked ? scheme.error : scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
