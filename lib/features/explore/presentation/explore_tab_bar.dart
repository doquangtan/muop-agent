import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/explore/presentation/state/explore_workbench_state.dart';

/// Thanh tab kiểu VS Code cho khu vực soạn thảo của workbench Explore:
/// - Hiển thị tên tệp, biểu tượng loại tệp, chấm tròn khi chưa lưu (`isDirty`)
/// - Hỗ trợ nút đóng, nhấn chuột giữa để đóng, cuộn ngang khi nhiều tab
/// - Làm nổi bật tab đang chọn, animation chuyển trạng thái tại chỗ tôn trọng `reduceMotionOf`
class ExploreTabBar extends StatefulWidget {
  const ExploreTabBar({
    super.key,
    required this.tabs,
    required this.activePath,
    required this.projectRoot,
    required this.onSelectTab,
    required this.onCloseTab,
    this.sidebarCollapsed = false,
    this.onToggleSidebar,
  });

  final List<ExploreTabState> tabs;
  final String? activePath;
  final String projectRoot;
  final ValueChanged<String> onSelectTab;
  final ValueChanged<String> onCloseTab;
  final bool sidebarCollapsed;
  final VoidCallback? onToggleSidebar;

  @override
  State<ExploreTabBar> createState() => _ExploreTabBarState();
}

class _ExploreTabBarState extends State<ExploreTabBar> {
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || !_scrollController.hasClients) return;
    final delta = event.scrollDelta.dx != 0
        ? event.scrollDelta.dx
        : event.scrollDelta.dy;
    if (delta == 0) return;
    final pos = _scrollController.position;
    final target = (pos.pixels + delta).clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    if (target != pos.pixels) {
      _scrollController.jumpTo(target);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final isMac = defaultTargetPlatform == TargetPlatform.macOS;
    final mod = isMac ? 'Cmd' : 'Ctrl';
    final animDuration = reduceMotionOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 150);

    return Container(
      key: const Key('explore-tab-bar'),
      height: 36,
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        border: Border(
          bottom: BorderSide(color: scheme.outlineVariant, width: 0.8),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.sidebarCollapsed && widget.onToggleSidebar != null)
            Tooltip(
              message: 'Hiện cây thư mục ($mod+B)',
              child: InkWell(
                key: const Key('explore-expand-sidebar-button'),
                onTap: widget.onToggleSidebar,
                child: Container(
                  width: 36,
                  decoration: BoxDecoration(
                    border: Border(
                      right: BorderSide(
                        color: scheme.outlineVariant,
                        width: 0.8,
                      ),
                    ),
                  ),
                  child: Icon(
                    Icons.view_sidebar_outlined,
                    size: 16,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          Expanded(
            child: Listener(
              onPointerSignal: _handlePointerSignal,
              child: SingleChildScrollView(
                controller: _scrollController,
                scrollDirection: Axis.horizontal,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final tab in widget.tabs)
                      _ExploreTabItem(
                        key: ValueKey('explore-tab:${tab.path}'),
                        tab: tab,
                        isActive: tab.path == widget.activePath,
                        tooltip: exploreRelativePath(
                          tab.path,
                          widget.projectRoot,
                        ),
                        animDuration: animDuration,
                        onSelect: () => widget.onSelectTab(tab.path),
                        onClose: () => widget.onCloseTab(tab.path),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ExploreTabItem extends StatefulWidget {
  const _ExploreTabItem({
    super.key,
    required this.tab,
    required this.isActive,
    required this.tooltip,
    required this.animDuration,
    required this.onSelect,
    required this.onClose,
  });

  final ExploreTabState tab;
  final bool isActive;
  final String tooltip;
  final Duration animDuration;
  final VoidCallback onSelect;
  final VoidCallback onClose;

  @override
  State<_ExploreTabItem> createState() => _ExploreTabItemState();
}

class _ExploreTabItemState extends State<_ExploreTabItem> {
  bool _hovered = false;

  IconData _fileIcon(String name) {
    final lower = name.toLowerCase();
    if (lower.endsWith('.png') ||
        lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.gif') ||
        lower.endsWith('.webp') ||
        lower.endsWith('.svg')) {
      return Icons.image_outlined;
    }
    if (lower.endsWith('.md') || lower.endsWith('.markdown')) {
      return Icons.article_outlined;
    }
    if (lower.endsWith('.json') ||
        lower.endsWith('.yaml') ||
        lower.endsWith('.yml') ||
        lower.endsWith('.toml')) {
      return Icons.data_object_rounded;
    }
    if (lower.endsWith('.dart') ||
        lower.endsWith('.rs') ||
        lower.endsWith('.go') ||
        lower.endsWith('.ts') ||
        lower.endsWith('.tsx') ||
        lower.endsWith('.js') ||
        lower.endsWith('.py')) {
      return Icons.code_rounded;
    }
    return Icons.description_outlined;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final tab = widget.tab;
    final isActive = widget.isActive;
    final highContrast = MediaQuery.highContrastOf(context);

    final bgColor = isActive
        ? scheme.surfaceContainer
        : (_hovered
              ? scheme.onSurface.withValues(alpha: highContrast ? 0.12 : 0.05)
              : Colors.transparent);

    final nameColor = tab.isDeletedOnServer
        ? scheme.error
        : (isActive ? scheme.onSurface : scheme.onSurfaceVariant);

    final iconColor = tab.isDeletedOnServer
        ? scheme.error
        : (tab.hasConflict
              ? status.warning
              : (isActive ? scheme.primary : scheme.onSurfaceVariant));

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (event) {
          if (event.buttons == kMiddleMouseButton) {
            widget.onClose();
          }
        },
        child: Tooltip(
          message: widget.tooltip,
          waitDuration: const Duration(milliseconds: 500),
          child: InkWell(
            onTap: widget.onSelect,
            child: AnimatedContainer(
              duration: widget.animDuration,
              curve: Curves.easeOutCubic,
              constraints: const BoxConstraints(minWidth: 96, maxWidth: 220),
              padding: const EdgeInsets.only(left: 10, right: 6),
              decoration: BoxDecoration(
                color: bgColor,
                border: Border(
                  top: BorderSide(
                    color: isActive ? scheme.primary : Colors.transparent,
                    width: 2.0,
                  ),
                  right: BorderSide(
                    color: scheme.outlineVariant.withValues(alpha: 0.7),
                    width: 0.8,
                  ),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(_fileIcon(tab.name), size: 14, color: iconColor),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      tab.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        color: nameColor,
                        fontWeight: isActive
                            ? FontWeight.w600
                            : FontWeight.w400,
                        decoration: tab.isDeletedOnServer
                            ? TextDecoration.lineThrough
                            : null,
                        decorationColor: scheme.error,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  AnimatedSwitcher(
                    duration: widget.animDuration,
                    child: tab.isSaving
                        ? Padding(
                            key: ValueKey('tab-saving:${tab.path}'),
                            padding: const EdgeInsets.only(right: 4),
                            child: ThrottledSpinner(
                              size: 10,
                              strokeWidth: 1.6,
                              color: scheme.primary,
                            ),
                          )
                        : tab.isDirty
                        ? Padding(
                            key: ValueKey('explore-tab-dirty:${tab.path}'),
                            padding: const EdgeInsets.only(right: 4),
                            child: Container(
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                color: status.warning,
                                shape: BoxShape.circle,
                              ),
                            ),
                          )
                        : const SizedBox.shrink(key: ValueKey('tab-clean')),
                  ),
                  Tooltip(
                    message: 'Đóng tab',
                    child: InkWell(
                      key: ValueKey('explore-tab-close:${tab.path}'),
                      onTap: widget.onClose,
                      borderRadius: BorderRadius.circular(4),
                      child: Padding(
                        padding: const EdgeInsets.all(3),
                        child: Icon(
                          Icons.close_rounded,
                          size: 13,
                          color: (isActive || _hovered)
                              ? scheme.onSurfaceVariant
                              : scheme.onSurfaceVariant.withValues(alpha: 0.55),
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
    );
  }
}
