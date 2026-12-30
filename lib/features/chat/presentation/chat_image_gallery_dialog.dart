import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';

/// Mở hộp thoại xem thư viện ảnh kèm nút trái/phải, phím tắt và dãy thumbnail cuộn ngang.
Future<void> showChatImageGalleryDialog({
  required BuildContext context,
  required int itemCount,
  required int initialIndex,
  required Widget Function(BuildContext context, int index) fullImageBuilder,
  required Widget Function(BuildContext context, int index) thumbBuilder,
  String Function(int index)? labelBuilder,
}) {
  if (itemCount <= 0) return Future<void>.value();
  return showDialog<void>(
    context: context,
    builder: (_) => ChatImageGalleryDialog(
      itemCount: itemCount,
      initialIndex: initialIndex,
      fullImageBuilder: fullImageBuilder,
      thumbBuilder: thumbBuilder,
      labelBuilder: labelBuilder,
    ),
  );
}

/// Hộp thoại xem thư viện ảnh trong chat với [PageView], [InteractiveViewer], nút điều hướng và dãy thumbnail.
class ChatImageGalleryDialog extends StatefulWidget {
  const ChatImageGalleryDialog({
    super.key,
    required this.itemCount,
    required this.initialIndex,
    required this.fullImageBuilder,
    required this.thumbBuilder,
    this.labelBuilder,
  });

  final int itemCount;
  final int initialIndex;
  final Widget Function(BuildContext context, int index) fullImageBuilder;
  final Widget Function(BuildContext context, int index) thumbBuilder;
  final String Function(int index)? labelBuilder;

  @override
  State<ChatImageGalleryDialog> createState() => _ChatImageGalleryDialogState();
}

class _ChatImageGalleryDialogState extends State<ChatImageGalleryDialog> {
  static const double _thumbSize = 56;
  static const double _thumbGap = 8;
  static const double _thumbExtent = _thumbSize + _thumbGap;
  static const double _thumbStripHorizontalPadding = 12;

  late int _currentIndex;
  late final PageController _pageController;
  final ScrollController _thumbScrollController = ScrollController();
  final FocusNode _focusNode = FocusNode();
  int? _animatingToIndex;

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.itemCount > 0
        ? widget.initialIndex.clamp(0, widget.itemCount - 1)
        : 0;
    _pageController = PageController(initialPage: _currentIndex);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _scrollThumbIntoView(_currentIndex, animate: false);
    });
  }

  @override
  void dispose() {
    _pageController.dispose();
    _thumbScrollController.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _goTo(int index) {
    if (widget.itemCount <= 0) return;
    final clamped = index.clamp(0, widget.itemCount - 1);
    if (clamped == _currentIndex) return;
    final reduceMotion = reduceMotionOf(context);
    setState(() => _currentIndex = clamped);
    if (reduceMotion) {
      _animatingToIndex = null;
      _pageController.jumpToPage(clamped);
    } else {
      _animatingToIndex = clamped;
      _pageController
          .animateToPage(
            clamped,
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOutCubic,
          )
          .whenComplete(() {
            if (_animatingToIndex == clamped) {
              _animatingToIndex = null;
            }
          });
    }
    _scrollThumbIntoView(clamped);
  }

  void _onPageChanged(int index) {
    if (_animatingToIndex != null && index != _animatingToIndex) return;
    if (index == _animatingToIndex) {
      _animatingToIndex = null;
    }
    if (index == _currentIndex) return;
    setState(() => _currentIndex = index);
    _scrollThumbIntoView(index);
  }

  void _scrollThumbIntoView(int index, {bool animate = true}) {
    if (!_thumbScrollController.hasClients) return;
    final position = _thumbScrollController.position;
    final maxScroll = position.maxScrollExtent;
    if (maxScroll <= 0) return;
    final viewport = position.viewportDimension;
    final itemCenter =
        _thumbStripHorizontalPadding + index * _thumbExtent + _thumbSize / 2;
    final target = (itemCenter - viewport / 2).clamp(0.0, maxScroll);
    final reduceMotion = reduceMotionOf(context);
    if (!animate || reduceMotion) {
      _thumbScrollController.jumpTo(target);
    } else {
      _thumbScrollController.animateTo(
        target,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
      );
    }
  }

  Widget _buildNavButton({
    required Key key,
    required String tooltip,
    required IconData icon,
    required VoidCallback? onPressed,
    required ColorScheme scheme,
    required bool highContrast,
  }) {
    return IconButton(
      key: key,
      tooltip: tooltip,
      onPressed: onPressed,
      icon: Icon(icon),
      style: IconButton.styleFrom(
        shape: const CircleBorder(),
        backgroundColor: scheme.surfaceContainerHigh.withValues(
          alpha: highContrast ? 1.0 : 0.92,
        ),
        disabledBackgroundColor: scheme.surfaceContainerHigh.withValues(
          alpha: highContrast ? 0.65 : 0.45,
        ),
        foregroundColor: scheme.onSurface,
        disabledForegroundColor: scheme.onSurface.withValues(alpha: 0.35),
        side: BorderSide(
          color: highContrast ? scheme.outline : scheme.outlineVariant,
          width: highContrast ? 1.2 : 0.8,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.itemCount <= 0) return const SizedBox.shrink();
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final highContrast = MediaQuery.highContrastOf(context);
    final reduceMotion = reduceMotionOf(context);
    final borderColor = highContrast ? scheme.outline : scheme.outlineVariant;
    final label = widget.labelBuilder?.call(_currentIndex) ?? '';
    final hasMultiple = widget.itemCount > 1;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () {
          if (_currentIndex > 0) _goTo(_currentIndex - 1);
        },
        const SingleActivator(LogicalKeyboardKey.arrowRight): () {
          if (_currentIndex < widget.itemCount - 1) _goTo(_currentIndex + 1);
        },
        const SingleActivator(LogicalKeyboardKey.escape): () {
          Navigator.of(context).maybePop();
        },
      },
      child: Focus(
        focusNode: _focusNode,
        autofocus: true,
        child: Dialog(
          insetPadding: const EdgeInsets.all(16),
          backgroundColor: scheme.surfaceContainerHigh,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(
              color: borderColor,
              width: highContrast ? 1.2 : 0.8,
            ),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1120, maxHeight: 820),
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
                  child: Row(
                    children: [
                      Text(
                        '${_currentIndex + 1} / ${widget.itemCount}',
                        key: const Key('gallery-counter'),
                        style: textTheme.labelLarge?.copyWith(
                          color: scheme.onSurface,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (label.isNotEmpty) ...[
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ] else
                        const Spacer(),
                      IconButton(
                        key: const Key('gallery-close-btn'),
                        tooltip: 'Đóng',
                        onPressed: () => Navigator.of(context).maybePop(),
                        icon: const Icon(Icons.close_rounded),
                      ),
                    ],
                  ),
                ),
                Divider(height: 1, color: borderColor),
                Expanded(
                  child: ColoredBox(
                    color: highContrast
                        ? scheme.surface
                        : scheme.surfaceContainerLowest,
                    child: Stack(
                      children: [
                        PageView.builder(
                          key: const Key('gallery-page-view'),
                          controller: _pageController,
                          itemCount: widget.itemCount,
                          onPageChanged: _onPageChanged,
                          itemBuilder: (ctx, i) => Center(
                            child: InteractiveViewer(
                              minScale: 0.8,
                              maxScale: 4.0,
                              child: widget.fullImageBuilder(ctx, i),
                            ),
                          ),
                        ),
                        if (hasMultiple) ...[
                          Align(
                            alignment: Alignment.centerLeft,
                            child: Padding(
                              padding: const EdgeInsets.only(left: 12),
                              child: _buildNavButton(
                                key: const Key('gallery-prev-btn'),
                                tooltip: 'Ảnh trước',
                                icon: Icons.chevron_left_rounded,
                                onPressed: _currentIndex > 0
                                    ? () => _goTo(_currentIndex - 1)
                                    : null,
                                scheme: scheme,
                                highContrast: highContrast,
                              ),
                            ),
                          ),
                          Align(
                            alignment: Alignment.centerRight,
                            child: Padding(
                              padding: const EdgeInsets.only(right: 12),
                              child: _buildNavButton(
                                key: const Key('gallery-next-btn'),
                                tooltip: 'Ảnh tiếp theo',
                                icon: Icons.chevron_right_rounded,
                                onPressed: _currentIndex < widget.itemCount - 1
                                    ? () => _goTo(_currentIndex + 1)
                                    : null,
                                scheme: scheme,
                                highContrast: highContrast,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                if (hasMultiple) ...[
                  Divider(height: 1, color: borderColor),
                  SizedBox(
                    height: 72,
                    child: Center(
                      child: ListView.separated(
                        key: const Key('gallery-thumb-strip'),
                        controller: _thumbScrollController,
                        scrollDirection: Axis.horizontal,
                        shrinkWrap: true,
                        padding: const EdgeInsets.symmetric(
                          horizontal: _thumbStripHorizontalPadding,
                          vertical: 8,
                        ),
                        itemCount: widget.itemCount,
                        separatorBuilder: (_, _) =>
                            const SizedBox(width: _thumbGap),
                        itemBuilder: (ctx, i) {
                          final isSelected = i == _currentIndex;
                          return GestureDetector(
                            key: Key('gallery-thumb-$i'),
                            onTap: () => _goTo(i),
                            child: AnimatedContainer(
                              width: _thumbSize,
                              height: _thumbSize,
                              duration: reduceMotion
                                  ? Duration.zero
                                  : const Duration(milliseconds: 160),
                              curve: Curves.easeOutCubic,
                              foregroundDecoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(
                                  color: isSelected
                                      ? scheme.primary
                                      : borderColor,
                                  width: isSelected ? 2.5 : 1,
                                ),
                              ),
                              child: Opacity(
                                opacity: isSelected ? 1.0 : 0.62,
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(7),
                                  child: widget.thumbBuilder(ctx, i),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
