import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/explore/domain/explore_repository.dart';
import 'package:muop_agent/features/explore/presentation/editor/code_editor_controller.dart';
import 'package:muop_agent/features/explore/presentation/editor/code_editor_pane.dart';
import 'package:muop_agent/features/explore/presentation/editor/code_language.dart';
import 'package:muop_agent/features/explore/presentation/state/explore_workbench_state.dart';
import 'package:muop_agent/features/projects/presentation/project_tree_explorer.dart';
import 'package:muop_agent/features/server_files/domain/server_files_repository.dart';
import 'package:muop_agent/features/server_files/presentation/server_file_browser_sheet.dart';

/// Ngưỡng chiều rộng để chuyển giữa bố cục desktop (cây + tab + soạn thảo)
/// và bố cục mobile (cây toàn màn hình / soạn thảo toàn màn hình).
const double kExploreDesktopBreakpoint = 720.0;

enum _CloseDirtyDecision { save, discard, cancel }

enum _SplitterVisualState { idle, hovered, dragging }

/// Workbench Explore kiểu VS Code: cột cây thư mục bên trái + khu soạn thảo nhiều tab bên phải.
///
/// Trạng thái (tab, bộ đệm, lịch sử hoàn tác, vị trí cuộn) được quản lý bởi
/// [exploreWorkbenchProvider] khóa theo `(serverAddress, projectRoot)`, nên còn nguyên
/// khi chuyển sang công cụ khác rồi quay lại Explore và cô lập giữa các máy chủ.
class ExploreWorkbench extends ConsumerStatefulWidget {
  const ExploreWorkbench({
    super.key,
    required this.serverAddress,
    required this.projectRoot,
    this.projectName = '',
    this.fileStatuses = const {},
    required this.onDownloadFile,
    this.filesRepository,
    this.exploreRepository,
  });

  final String serverAddress;
  final String projectRoot;
  final String projectName;
  final Map<String, ExplorerChangeStatus> fileStatuses;
  final ValueChanged<String> onDownloadFile;
  final ServerFilesRepository? filesRepository;
  final ExploreRepository? exploreRepository;

  @override
  ConsumerState<ExploreWorkbench> createState() => _ExploreWorkbenchState();
}

class _ExploreWorkbenchState extends ConsumerState<ExploreWorkbench> {
  final FocusNode _workbenchFocusNode = FocusNode(
    debugLabel: 'ExploreWorkbench',
  );
  double? _draggingSidebarWidth;

  ExploreWorkbenchKey get _workbenchKey => ExploreWorkbenchKey(
    serverAddress: widget.serverAddress,
    projectRoot: widget.projectRoot,
  );

  String get _normalizedRoot => _workbenchKey.projectRoot;

  ExploreWorkbenchNotifier get _notifier =>
      ref.read(exploreWorkbenchProvider(_workbenchKey).notifier);

  @override
  void initState() {
    super.initState();
    _syncNotifierConfig();
  }

  @override
  void didUpdateWidget(covariant ExploreWorkbench oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.projectRoot != widget.projectRoot ||
        oldWidget.serverAddress != widget.serverAddress ||
        oldWidget.filesRepository != widget.filesRepository ||
        oldWidget.exploreRepository != widget.exploreRepository) {
      _syncNotifierConfig();
    }
  }

  void _syncNotifierConfig() {
    _notifier.configure(
      serverAddress: widget.serverAddress,
      filesRepository: widget.filesRepository,
      exploreRepository: widget.exploreRepository,
    );
  }

  @override
  void dispose() {
    _workbenchFocusNode.dispose();
    super.dispose();
  }

  Future<void> _requestCloseTab(String path) async {
    final key = _workbenchKey;
    final state = ref.read(exploreWorkbenchProvider(key));
    final tab = state.tabByPath(path);
    if (tab == null || tab.isBusy) return;
    final notifier = ref.read(exploreWorkbenchProvider(key).notifier);

    if (!tab.isDirty || tab.isReadOnlyViewer) {
      notifier.forceCloseTab(path);
      return;
    }

    final decision = await showDialog<_CloseDirtyDecision>(
      context: context,
      builder: (ctx) {
        final scheme = ctx.scheme;
        return AlertDialog(
          title: const Text('Lưu thay đổi trước khi đóng?'),
          content: Text('Tệp "${tab.name}" có thay đổi chưa lưu.'),
          actions: [
            TextButton(
              onPressed: () =>
                  Navigator.of(ctx).pop(_CloseDirtyDecision.cancel),
              child: const Text('Hủy'),
            ),
            TextButton(
              style: TextButton.styleFrom(foregroundColor: scheme.error),
              onPressed: () =>
                  Navigator.of(ctx).pop(_CloseDirtyDecision.discard),
              child: const Text('Không lưu'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(_CloseDirtyDecision.save),
              child: const Text('Lưu'),
            ),
          ],
        );
      },
    );

    if (!mounted ||
        decision == null ||
        decision == _CloseDirtyDecision.cancel) {
      return;
    }
    if (notifier != _notifier) return;
    final current = ref
        .read(exploreWorkbenchProvider(_workbenchKey))
        .tabs
        .where((t) => t.id == tab.id)
        .firstOrNull;
    if (current == null || current.isBusy) return;
    if (decision == _CloseDirtyDecision.discard) {
      notifier.forceCloseTab(current.path);
    } else if (current.isDetachedDraft || current.wasRecreatedOnServer) {
      await _saveExploreTabAs(context, current, notifier, closeAfterSave: true);
    } else {
      await notifier.saveTab(current.path, closeAfterSave: true);
    }
  }

  void _handleSaveActive() {
    final active = ref
        .read(exploreWorkbenchProvider(_workbenchKey))
        .activeTab;
    if (active == null || !active.canEdit || active.isBusy) return;
    _saveExploreTab(context, active, _notifier);
  }

  void _handleCloseActive() {
    final active = ref
        .read(exploreWorkbenchProvider(_workbenchKey))
        .activeTab;
    if (active == null) return;
    _requestCloseTab(active.path);
  }

  Map<ShortcutActivator, VoidCallback> _buildShortcuts({
    required bool isDesktop,
  }) {
    final isMac = defaultTargetPlatform == TargetPlatform.macOS;
    return {
      SingleActivator(LogicalKeyboardKey.keyS, control: !isMac, meta: isMac):
          _handleSaveActive,
      SingleActivator(LogicalKeyboardKey.keyW, control: !isMac, meta: isMac):
          _handleCloseActive,
      if (isDesktop)
        SingleActivator(LogicalKeyboardKey.keyB, control: !isMac, meta: isMac):
            _notifier.toggleSidebar,
      SingleActivator(
        LogicalKeyboardKey.tab,
        control: !isMac,
        meta: isMac,
      ): () =>
          _notifier.selectRelativeTab(1),
      SingleActivator(
        LogicalKeyboardKey.tab,
        control: !isMac,
        meta: isMac,
        shift: true,
      ): () =>
          _notifier.selectRelativeTab(-1),
      SingleActivator(
        LogicalKeyboardKey.pageDown,
        control: !isMac,
        meta: isMac,
      ): () =>
          _notifier.selectRelativeTab(1),
      SingleActivator(
        LogicalKeyboardKey.pageUp,
        control: !isMac,
        meta: isMac,
      ): () =>
          _notifier.selectRelativeTab(-1),
    };
  }

  Widget _buildTree({
    required ExploreWorkbenchState state,
    required bool isDesktop,
    required ServerFilesRepository filesRepo,
    required ExploreRepository exploreRepo,
  }) {
    return ProjectTreeExplorer(
      key: ValueKey('tree:${widget.serverAddress}:${widget.projectRoot}'),
      serverAddress: widget.serverAddress,
      rootPath: widget.projectRoot,
      selectedFilePath: state.activeTab?.isDetachedDraft == true
          ? null
          : state.activePath,
      fileStatuses: widget.fileStatuses,
      onCollapse: isDesktop ? _notifier.toggleSidebar : null,
      onOpenFile: (path) => _notifier.openFile(
        path,
        activate: true,
        enterMobileEditor: !isDesktop,
      ),
      onPathCreated: _notifier.onPathCreated,
      onPathRenamed: _notifier.onPathRenamed,
      onPathDeleted: _notifier.onPathDeleted,
      filesRepository: filesRepo,
      exploreRepository: exploreRepo,
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(exploreWorkbenchProvider(_workbenchKey));
    final defaultFilesRepo = ref.watch(exploreServerFilesRepositoryProvider);
    final defaultExploreRepo = ref.watch(exploreRepositoryProvider);
    final filesRepo = widget.filesRepository ?? defaultFilesRepo;
    final exploreRepo = widget.exploreRepository ?? defaultExploreRepo;

    final scheme = context.scheme;
    final animDuration = reduceMotionOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 180);

    return LayoutBuilder(
      builder: (context, constraints) {
        final isDesktop = constraints.maxWidth >= kExploreDesktopBreakpoint;

        final Widget content = isDesktop
            ? _buildDesktopLayout(
                context: context,
                state: state,
                totalWidth: constraints.maxWidth,
                animDuration: animDuration,
                filesRepo: filesRepo,
                exploreRepo: exploreRepo,
              )
            : _buildMobileLayout(
                context: context,
                state: state,
                animDuration: animDuration,
                filesRepo: filesRepo,
                exploreRepo: exploreRepo,
              );

        return CallbackShortcuts(
          bindings: _buildShortcuts(isDesktop: isDesktop),
          child: Focus(
            focusNode: _workbenchFocusNode,
            child: ColoredBox(color: scheme.surface, child: content),
          ),
        );
      },
    );
  }

  Widget _buildDesktopLayout({
    required BuildContext context,
    required ExploreWorkbenchState state,
    required double totalWidth,
    required Duration animDuration,
    required ServerFilesRepository filesRepo,
    required ExploreRepository exploreRepo,
  }) {
    final scheme = context.scheme;
    const dividerWidth = 8.0;
    final maxSidebarWidth = math.max(
      kExploreMinSidebarWidth,
      totalWidth - dividerWidth - 300.0,
    );
    final rawWidth = _draggingSidebarWidth ?? state.sidebarWidth;
    final effectiveSidebarWidth = rawWidth
        .clamp(kExploreMinSidebarWidth, maxSidebarWidth)
        .toDouble();

    final activeTab = state.activeTab;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _MotionAnimatedSize(
          duration: animDuration,
          alignment: Alignment.centerLeft,
          child: state.sidebarCollapsed
              ? const SizedBox.shrink()
              : SizedBox(
                  key: const Key('explore-sidebar-pane'),
                  width: effectiveSidebarWidth,
                  child: ColoredBox(
                    color: scheme.surfaceContainerLow,
                    child: _buildTree(
                      state: state,
                      isDesktop: true,
                      filesRepo: filesRepo,
                      exploreRepo: exploreRepo,
                    ),
                  ),
                ),
        ),
        if (!state.sidebarCollapsed)
          _ExploreSidebarDivider(
            width: dividerWidth,
            onDragStart: () {
              setState(() => _draggingSidebarWidth = effectiveSidebarWidth);
            },
            onDragDelta: (dx) {
              setState(() {
                final base = _draggingSidebarWidth ?? effectiveSidebarWidth;
                _draggingSidebarWidth = (base + dx)
                    .clamp(kExploreMinSidebarWidth, maxSidebarWidth)
                    .toDouble();
              });
            },
            onDragEnd: () {
              final finalWidth = _draggingSidebarWidth;
              setState(() => _draggingSidebarWidth = null);
              if (finalWidth != null) {
                _notifier.setSidebarWidth(finalWidth);
              }
            },
            onDoubleTap: () {
              setState(() => _draggingSidebarWidth = null);
              _notifier.resetSidebarWidth();
            },
          ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _MotionAnimatedSize(
                duration: animDuration,
                alignment: Alignment.topCenter,
                child: (state.tabs.isNotEmpty || state.sidebarCollapsed)
                    ? _ExploreDesktopTabBar(
                        tabs: state.tabs,
                        activePath: state.activePath,
                        projectRoot: _normalizedRoot,
                        sidebarCollapsed: state.sidebarCollapsed,
                        onToggleSidebar: _notifier.toggleSidebar,
                        onSelectTab: (path) =>
                            _notifier.selectTab(path, enterMobileEditor: false),
                        onCloseTab: _requestCloseTab,
                      )
                    : const SizedBox.shrink(),
              ),
              Expanded(
                child: AnimatedSwitcher(
                  duration: animDuration,
                  child: activeTab == null
                      ? _ExploreEmptyState(
                          key: const ValueKey('explore-empty-state'),
                          sidebarCollapsed: state.sidebarCollapsed,
                          onShowSidebar: _notifier.toggleSidebar,
                        )
                      : _ExploreTabWorkspace(
                          key: ValueKey('explore-workspace:${activeTab.id}'),
                          tab: activeTab,
                          controller: _notifier.controllerFor(activeTab.path),
                          notifier: _notifier,
                          serverAddress: widget.serverAddress,
                          projectRoot: _normalizedRoot,
                          onDownloadFile: widget.onDownloadFile,
                          isMobile: false,
                          onCloseTab: () => _requestCloseTab(activeTab.path),
                        ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Future<void> _showMobileTabsSheet(BuildContext context) async {
    final key = _workbenchKey;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetCtx) {
        return SafeArea(
          child: Consumer(
            builder: (ctx, sheetRef, _) {
              final wbState = sheetRef.watch(exploreWorkbenchProvider(key));
              final tabs = wbState.tabs;
              final scheme = ctx.scheme;
              final status = ctx.status;
              final textTheme = Theme.of(ctx).textTheme;

              return ConstrainedBox(
                key: const Key('explore-mobile-tabs-sheet'),
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.sizeOf(ctx).height * 0.65,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                      child: Row(
                        children: [
                          Icon(
                            Icons.tab_rounded,
                            size: 18,
                            color: scheme.primary,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Tab đang mở (${tabs.length})',
                              style: textTheme.titleSmall?.copyWith(
                                color: scheme.onSurface,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Divider(height: 1, color: scheme.outlineVariant),
                    if (tabs.isEmpty)
                      Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          'Chưa có tab nào đang mở',
                          textAlign: TextAlign.center,
                          style: textTheme.bodyMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      )
                    else
                      Flexible(
                        child: ListView.separated(
                          shrinkWrap: true,
                          itemCount: tabs.length,
                          separatorBuilder: (_, _) => Divider(
                            height: 1,
                            color: scheme.outlineVariant.withValues(alpha: 0.5),
                          ),
                          itemBuilder: (_, index) {
                            final tab = tabs[index];
                            final isActive = tab.path == wbState.activePath;
                            final rel = exploreRelativePath(
                              tab.path,
                              key.projectRoot,
                            );
                            final closeTooltip = _closeTabTooltip(tab);
                            return ListTile(
                              key: ValueKey(
                                'explore-mobile-tab-item:${tab.path}',
                              ),
                              dense: true,
                              selected: isActive,
                              selectedTileColor: scheme.primary.withValues(
                                alpha: 0.08,
                              ),
                              leading: Icon(
                                _exploreFileIcon(tab.name),
                                size: 18,
                                color: tab.isDeletedOnServer
                                    ? scheme.error
                                    : (tab.hasConflict
                                          ? status.warning
                                          : (isActive
                                                ? scheme.primary
                                                : scheme.onSurfaceVariant)),
                              ),
                              title: Row(
                                children: [
                                  Flexible(
                                    child: Text(
                                      tab.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: textTheme.bodyMedium?.copyWith(
                                        color: tab.isDeletedOnServer
                                            ? scheme.error
                                            : scheme.onSurface,
                                        fontWeight: isActive
                                            ? FontWeight.w600
                                            : FontWeight.w500,
                                        decoration: tab.isDeletedOnServer
                                            ? TextDecoration.lineThrough
                                            : null,
                                        decorationColor: scheme.error,
                                      ),
                                    ),
                                  ),
                                  if (tab.isDirty) ...[
                                    const SizedBox(width: 6),
                                    Container(
                                      key: ValueKey(
                                        'explore-mobile-tab-dirty:${tab.path}',
                                      ),
                                      width: 7,
                                      height: 7,
                                      decoration: BoxDecoration(
                                        color: status.warning,
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                              subtitle: Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      rel,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: textTheme.labelSmall?.copyWith(
                                        color: scheme.onSurfaceVariant,
                                      ),
                                    ),
                                  ),
                                  if (tab.isSaving) ...[
                                    const SizedBox(width: 6),
                                    Text(
                                      'Đang lưu…',
                                      style: textTheme.labelSmall?.copyWith(
                                        color: scheme.primary,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ] else if (tab.isDeletedOnServer) ...[
                                    const SizedBox(width: 6),
                                    Text(
                                      'Đã bị xóa',
                                      key: ValueKey(
                                        'explore-mobile-tab-deleted:${tab.path}',
                                      ),
                                      style: textTheme.labelSmall?.copyWith(
                                        color: scheme.error,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ] else if (tab.hasConflict) ...[
                                    const SizedBox(width: 6),
                                    Text(
                                      'Xung đột',
                                      style: textTheme.labelSmall?.copyWith(
                                        color: status.warning,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ] else if (tab.isDirty) ...[
                                    const SizedBox(width: 6),
                                    Text(
                                      'Chưa lưu',
                                      style: textTheme.labelSmall?.copyWith(
                                        color: status.warning,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                              onTap: () {
                                Navigator.of(sheetCtx).pop();
                                sheetRef
                                    .read(exploreWorkbenchProvider(key).notifier)
                                    .selectTab(
                                      tab.path,
                                      enterMobileEditor: true,
                                    );
                              },
                              trailing: IconButton(
                                key: ValueKey(
                                  'explore-mobile-tab-close:${tab.path}',
                                ),
                                tooltip: closeTooltip,
                                visualDensity: VisualDensity.compact,
                                onPressed: tab.isBusy
                                    ? null
                                    : () => _requestCloseTab(tab.path),
                                icon: Icon(
                                  Icons.close_rounded,
                                  size: 18,
                                  color: tab.isBusy
                                      ? scheme.onSurfaceVariant.withValues(
                                          alpha: 0.3,
                                        )
                                      : scheme.onSurfaceVariant,
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
        );
      },
    );
  }

  Widget _buildMobileLayout({
    required BuildContext context,
    required ExploreWorkbenchState state,
    required Duration animDuration,
    required ServerFilesRepository filesRepo,
    required ExploreRepository exploreRepo,
  }) {
    final activeTab = state.activeTab;
    final showEditor = state.mobileShowingEditor && activeTab != null;

    return AnimatedSwitcher(
      duration: animDuration,
      child: showEditor
          ? _ExploreTabWorkspace(
              key: ValueKey('explore-mobile-editor:${activeTab.id}'),
              tab: activeTab,
              openTabs: state.tabs,
              controller: _notifier.controllerFor(activeTab.path),
              notifier: _notifier,
              serverAddress: widget.serverAddress,
              projectRoot: _normalizedRoot,
              onDownloadFile: widget.onDownloadFile,
              isMobile: true,
              onBackMobile: _notifier.exitMobileEditor,
              onOpenMobileTabs: () => _showMobileTabsSheet(context),
              onCloseTab: () => _requestCloseTab(activeTab.path),
            )
          : KeyedSubtree(
              key: const ValueKey('explore-mobile-tree'),
              child: Column(
                children: [
                  if (state.tabs.isNotEmpty)
                    _MobileOpenTabsBar(
                      tabs: state.tabs,
                      onTap: () => _showMobileTabsSheet(context),
                    ),
                  Expanded(
                    child: _buildTree(
                      state: state,
                      isDesktop: false,
                      filesRepo: filesRepo,
                      exploreRepo: exploreRepo,
                    ),
                  ),
                ],
              ),
            ),
    );
  }
}

class _ExploreSidebarDivider extends StatefulWidget {
  const _ExploreSidebarDivider({
    required this.width,
    required this.onDragStart,
    required this.onDragDelta,
    required this.onDragEnd,
    required this.onDoubleTap,
  });

  final double width;
  final VoidCallback onDragStart;
  final ValueChanged<double> onDragDelta;
  final VoidCallback onDragEnd;
  final VoidCallback onDoubleTap;

  @override
  State<_ExploreSidebarDivider> createState() => _ExploreSidebarDividerState();
}

class _ExploreSidebarDividerState extends State<_ExploreSidebarDivider> {
  final ValueNotifier<_SplitterVisualState> _visualState =
      ValueNotifier<_SplitterVisualState>(_SplitterVisualState.idle);
  bool _hovered = false;
  bool _dragging = false;

  @override
  void dispose() {
    _visualState.dispose();
    super.dispose();
  }

  void _sync() {
    _visualState.value = _dragging
        ? _SplitterVisualState.dragging
        : (_hovered ? _SplitterVisualState.hovered : _SplitterVisualState.idle);
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      onEnter: (_) {
        _hovered = true;
        _sync();
      },
      onExit: (_) {
        _hovered = false;
        _sync();
      },
      child: GestureDetector(
        key: const Key('explore-workbench-divider'),
        behavior: HitTestBehavior.opaque,
        onDoubleTap: widget.onDoubleTap,
        onHorizontalDragStart: (_) {
          _dragging = true;
          _sync();
          widget.onDragStart();
        },
        onHorizontalDragUpdate: (details) =>
            widget.onDragDelta(details.delta.dx),
        onHorizontalDragEnd: (_) {
          _dragging = false;
          _sync();
          widget.onDragEnd();
        },
        onHorizontalDragCancel: () {
          _dragging = false;
          _sync();
          widget.onDragEnd();
        },
        child: SizedBox(
          width: widget.width,
          child: ValueListenableBuilder<_SplitterVisualState>(
            valueListenable: _visualState,
            builder: (context, visual, _) {
              final scheme = context.scheme;
              final highContrast = MediaQuery.highContrastOf(context);
              final duration = reduceMotionOf(context)
                  ? Duration.zero
                  : const Duration(milliseconds: 120);
              final (double lineWidth, Color color) = switch (visual) {
                _SplitterVisualState.idle => (
                  1.0,
                  highContrast ? scheme.outline : scheme.outlineVariant,
                ),
                _SplitterVisualState.hovered => (
                  2.5,
                  highContrast
                      ? scheme.primary
                      : scheme.primary.withValues(alpha: 0.65),
                ),
                _SplitterVisualState.dragging => (3.0, scheme.primary),
              };
              return Center(
                child: AnimatedContainer(
                  duration: duration,
                  curve: Curves.easeOutCubic,
                  width: lineWidth,
                  height: double.infinity,
                  decoration: BoxDecoration(
                    color: color,
                    borderRadius: BorderRadius.circular(lineWidth / 2),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

class _ExploreEmptyState extends StatelessWidget {
  const _ExploreEmptyState({
    super.key,
    required this.sidebarCollapsed,
    required this.onShowSidebar,
  });

  final bool sidebarCollapsed;
  final VoidCallback onShowSidebar;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final isMac = defaultTargetPlatform == TargetPlatform.macOS;
    final mod = isMac ? 'Cmd' : 'Ctrl';

    final hints = <(String, String)>[
      ('$mod+S', 'Lưu tệp'),
      ('$mod+W', 'Đóng tab'),
      ('$mod+B', 'Ẩn / hiện cây thư mục'),
      ('$mod+Tab', 'Chuyển tab'),
      ('$mod+F / $mod+G', 'Tìm kiếm / Tới dòng'),
    ];

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.code_rounded,
              size: 40,
              color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
            ),
            const SizedBox(height: 12),
            Text(
              'Chọn một tệp ở cột bên trái để bắt đầu',
              textAlign: TextAlign.center,
              style: textTheme.titleSmall?.copyWith(
                color: scheme.onSurface,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (sidebarCollapsed) ...[
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: onShowSidebar,
                icon: const Icon(Icons.view_sidebar_outlined, size: 16),
                label: Text('Hiện cây thư mục ($mod+B)'),
              ),
            ],
            const SizedBox(height: 18),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 320),
              child: Column(
                children: [
                  for (final (keys, desc) in hints)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 3),
                      child: Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: scheme.surfaceContainerHigh,
                              borderRadius: BorderRadius.circular(5),
                              border: Border.all(
                                color: scheme.outlineVariant,
                                width: 0.8,
                              ),
                            ),
                            child: Text(
                              keys,
                              style: textTheme.labelSmall?.copyWith(
                                fontFamily: 'monospace',
                                color: scheme.onSurface,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              desc,
                              style: textTheme.bodySmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Khu vực hiển thị 1 tab đang chọn: breadcrumb, thanh công cụ, banner trạng thái,
/// vùng soạn thảo (hoặc `FileDiffAndContentPane`) và thanh trạng thái đáy.
class _ExploreTabWorkspace extends StatelessWidget {
  const _ExploreTabWorkspace({
    super.key,
    required this.tab,
    this.openTabs = const [],
    required this.controller,
    required this.notifier,
    required this.serverAddress,
    required this.projectRoot,
    required this.onDownloadFile,
    required this.isMobile,
    this.onBackMobile,
    this.onOpenMobileTabs,
    required this.onCloseTab,
  });

  final ExploreTabState tab;
  final List<ExploreTabState> openTabs;
  final CodeEditorController? controller;
  final ExploreWorkbenchNotifier notifier;
  final String serverAddress;
  final String projectRoot;
  final ValueChanged<String> onDownloadFile;
  final bool isMobile;
  final VoidCallback? onBackMobile;
  final VoidCallback? onOpenMobileTabs;
  final VoidCallback onCloseTab;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final animDuration = reduceMotionOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 160);

    return ColoredBox(
      color: scheme.surfaceContainer,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (isMobile)
            _MobileEditorHeader(
              tab: tab,
              openTabs: openTabs,
              projectRoot: projectRoot,
              onBack: onBackMobile,
              onOpenTabs: onOpenMobileTabs,
              onClose: tab.isBusy ? null : onCloseTab,
            ),
          if (!isMobile)
            _ExploreBreadcrumbBar(tab: tab, projectRoot: projectRoot),
          _ExploreToolbar(
            tab: tab,
            controller: controller,
            notifier: notifier,
            animDuration: animDuration,
          ),
          _ExploreBanners(
            onCloseTab: onCloseTab,
            tab: tab,
            notifier: notifier,
            animDuration: animDuration,
          ),
          Expanded(child: _buildBody(context, animDuration)),
          if (tab.loadStatus == ExploreTabLoadStatus.ready)
            _ExploreStatusBar(
              tab: tab,
              controller: controller,
              animDuration: animDuration,
            ),
        ],
      ),
    );
  }

  Widget _buildBody(BuildContext context, Duration animDuration) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    if (tab.loadStatus == ExploreTabLoadStatus.loading) {
      return Center(
        key: ValueKey('tab-loading:${tab.path}'),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ThrottledSpinner(size: 22, strokeWidth: 2.2, color: scheme.primary),
            const SizedBox(height: 12),
            Text(
              'Đang mở tệp…',
              style: textTheme.bodyMedium?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    }

    if (tab.loadStatus == ExploreTabLoadStatus.error) {
      if (tab.isDeletedOnServer) {
        return Center(
          key: ValueKey('tab-deleted:${tab.path}'),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.delete_outline_rounded,
                  size: 36,
                  color: scheme.error,
                ),
                const SizedBox(height: 10),
                Text(
                  'Đã bị xóa',
                  textAlign: TextAlign.center,
                  style: textTheme.titleSmall?.copyWith(
                    color: scheme.error,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'Tệp đã bị xóa trên máy chủ trước khi tải xong.',
                  textAlign: TextAlign.center,
                  style: textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        );
      }
      return Center(
        key: ValueKey('tab-error:${tab.path}'),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.error_outline_rounded, size: 36, color: scheme.error),
              const SizedBox(height: 10),
              Text(
                tab.loadError?.isNotEmpty == true
                    ? tab.loadError!
                    : 'Không thể mở tệp',
                textAlign: TextAlign.center,
                style: textTheme.bodyMedium?.copyWith(color: scheme.onSurface),
              ),
              const SizedBox(height: 12),
              FilledButton.tonalIcon(
                onPressed: () => notifier.reloadTab(tab.path),
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: const Text('Thử lại'),
              ),
            ],
          ),
        ),
      );
    }

    if (tab.isReadOnlyViewer || tab.viewMode != ExploreTabViewMode.edit) {
      return FileDiffAndContentPane(
        key: ValueKey(
          'viewer:${tab.path}:${tab.viewMode.name}:${tab.viewerRevision}',
        ),
        serverAddress: serverAddress,
        filePath: tab.path,
        onDownloadFile: onDownloadFile,
        onClose: tab.isReadOnlyViewer
            ? null
            : () => notifier.setViewMode(tab.path, ExploreTabViewMode.edit),
      );
    }

    final ctrl = controller;
    if (ctrl == null) {
      return const SizedBox.shrink();
    }

    return _TabCodeEditorHost(
      key: ValueKey('editor-host:${tab.id}'),
      tabId: tab.id,
      path: tab.path,
      filePath: tab.filePath,
      controller: ctrl,
      notifier: notifier,
      onSave: () => _saveExploreTab(context, tab, notifier),
    );
  }
}

/// Bọc [CodeEditorPane] để khôi phục vị trí cuộn ngang/dọc mỗi khi chuyển qua lại giữa các tab
/// hoặc khi unmount rồi mount lại workbench Explore.
class _TabCodeEditorHost extends StatefulWidget {
  const _TabCodeEditorHost({
    super.key,
    required this.tabId,
    required this.path,
    required this.filePath,
    required this.controller,
    required this.notifier,
    required this.onSave,
  });

  final String tabId;
  final String path;
  final String filePath;
  final CodeEditorController controller;
  final ExploreWorkbenchNotifier notifier;
  final VoidCallback onSave;

  @override
  State<_TabCodeEditorHost> createState() => _TabCodeEditorHostState();
}

class _TabCodeEditorHostState extends State<_TabCodeEditorHost> {
  @override
  void initState() {
    super.initState();
    _scheduleRestoreScroll();
  }

  @override
  void didUpdateWidget(covariant _TabCodeEditorHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path ||
        oldWidget.controller != widget.controller) {
      _scheduleRestoreScroll();
    }
  }

  void _scheduleRestoreScroll() {
    final saved = widget.notifier.scrollOffsetsFor(widget.path);
    if (saved.vertical <= 0 && saved.horizontal <= 0) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final vScroller = widget.controller.scrollController.verticalScroller;
      if (saved.vertical > 0 && vScroller.hasClients) {
        final target = saved.vertical.clamp(
          vScroller.position.minScrollExtent,
          vScroller.position.maxScrollExtent,
        );
        if ((vScroller.offset - target).abs() > 0.5) {
          vScroller.jumpTo(target);
        }
      }
      final hScroller = widget.controller.scrollController.horizontalScroller;
      if (saved.horizontal > 0 && hScroller.hasClients) {
        final target = saved.horizontal.clamp(
          hScroller.position.minScrollExtent,
          hScroller.position.maxScrollExtent,
        );
        if ((hScroller.offset - target).abs() > 0.5) {
          hScroller.jumpTo(target);
        }
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return CodeEditorPane(
      key: ValueKey('code-editor:${widget.tabId}'),
      controller: widget.controller,
      filePath: widget.filePath,
      readOnly: false,
      onSave: widget.onSave,
    );
  }
}

class _MobileOpenTabsBar extends StatelessWidget {
  const _MobileOpenTabsBar({required this.tabs, required this.onTap});

  final List<ExploreTabState> tabs;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final textTheme = Theme.of(context).textTheme;
    final dirtyCount = tabs.where((t) => t.isDirty).length;
    final deletedCount = tabs.where((t) => t.isDeletedOnServer).length;

    return Material(
      color: scheme.surfaceContainerLow,
      child: InkWell(
        key: const Key('explore-mobile-tabs-button'),
        onTap: onTap,
        child: Container(
          height: 36,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(color: scheme.outlineVariant, width: 0.8),
            ),
          ),
          child: Row(
            children: [
              Icon(Icons.tab_rounded, size: 15, color: scheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Tab đang mở (${tabs.length})',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.labelMedium?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (dirtyCount > 0) ...[
                Container(
                  key: const Key('explore-mobile-tabs-dirty-badge'),
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    color: status.warning,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 6),
              ],
              if (deletedCount > 0) ...[
                Container(
                  key: const Key('explore-mobile-tabs-deleted-badge'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.errorContainer.withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Text(
                    'Đã bị xóa',
                    style: textTheme.labelSmall?.copyWith(
                      color: scheme.error,
                      fontWeight: FontWeight.w600,
                      fontSize: 10.5,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
              ],
              Icon(
                Icons.keyboard_arrow_down_rounded,
                size: 18,
                color: scheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MobileEditorHeader extends StatelessWidget {
  const _MobileEditorHeader({
    required this.tab,
    required this.openTabs,
    required this.projectRoot,
    this.onBack,
    this.onOpenTabs,
    required this.onClose,
  });

  final ExploreTabState tab;
  final List<ExploreTabState> openTabs;
  final String projectRoot;
  final VoidCallback? onBack;
  final VoidCallback? onOpenTabs;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final textTheme = Theme.of(context).textTheme;
    final rel = exploreRelativePath(tab.path, projectRoot);
    final anyOtherDirty = openTabs.any((t) => t.isDirty);
    final anyDeleted = openTabs.any((t) => t.isDeletedOnServer);

    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        border: Border(
          bottom: BorderSide(color: scheme.outlineVariant, width: 0.8),
        ),
      ),
      child: Row(
        children: [
          IconButton(
            key: const Key('explore-mobile-back'),
            tooltip: 'Quay lại cây thư mục',
            visualDensity: VisualDensity.compact,
            onPressed: onBack,
            icon: Icon(
              Icons.arrow_back_rounded,
              size: 19,
              color: scheme.onSurface,
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        tab.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.labelLarge?.copyWith(
                          color: tab.isDeletedOnServer
                              ? scheme.error
                              : scheme.onSurface,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (tab.isDirty) ...[
                      const SizedBox(width: 6),
                      Container(
                        key: ValueKey('explore-tab-dirty:${tab.path}'),
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: status.warning,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ],
                  ],
                ),
                Text(
                  rel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontSize: 10.5,
                  ),
                ),
              ],
            ),
          ),
          if (onOpenTabs != null && openTabs.isNotEmpty)
            Tooltip(
              message: 'Danh sách tab đang mở (${openTabs.length})',
              child: InkWell(
                key: const Key('explore-mobile-tabs-button'),
                onTap: onOpenTabs,
                borderRadius: BorderRadius.circular(6),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(
                      color: anyDeleted
                          ? scheme.error.withValues(alpha: 0.6)
                          : scheme.outlineVariant,
                      width: 0.8,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.tab_rounded,
                        size: 14,
                        color: anyDeleted
                            ? scheme.error
                            : scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '${openTabs.length}',
                        style: textTheme.labelSmall?.copyWith(
                          color: anyDeleted ? scheme.error : scheme.onSurface,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (anyOtherDirty || anyDeleted) ...[
                        const SizedBox(width: 4),
                        Container(
                          width: 6,
                          height: 6,
                          decoration: BoxDecoration(
                            color: anyDeleted ? scheme.error : status.warning,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          IconButton(
            tooltip: tab.isSaving
                ? 'Không thể đóng khi đang lưu'
                : (tab.isReloading
                      ? 'Không thể đóng khi đang tải lại'
                      : 'Đóng tệp'),
            visualDensity: VisualDensity.compact,
            onPressed: onClose,
            icon: Icon(
              Icons.close_rounded,
              size: 18,
              color: onClose == null
                  ? scheme.onSurfaceVariant.withValues(alpha: 0.3)
                  : scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

class _ExploreBreadcrumbBar extends StatelessWidget {
  const _ExploreBreadcrumbBar({required this.tab, required this.projectRoot});

  final ExploreTabState tab;
  final String projectRoot;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final relative = exploreRelativePath(tab.path, projectRoot);
    final segments = relative.split('/').where((s) => s.isNotEmpty).toList();

    return Container(
      key: const Key('explore-breadcrumb'),
      height: 26,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainer,
        border: Border(
          bottom: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: 0.65),
            width: 0.7,
          ),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (var i = 0; i < segments.length; i++) ...[
                    if (i > 0)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 2),
                        child: Icon(
                          Icons.chevron_right_rounded,
                          size: 14,
                          color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
                        ),
                      ),
                    Text(
                      segments[i],
                      style: textTheme.labelSmall?.copyWith(
                        color: i == segments.length - 1
                            ? (tab.isDeletedOnServer
                                  ? scheme.error
                                  : scheme.onSurface)
                            : scheme.onSurfaceVariant,
                        fontWeight: i == segments.length - 1
                            ? FontWeight.w600
                            : FontWeight.w400,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (tab.isReadOnlyViewer)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(5),
              ),
              child: Text(
                'Tệp này chỉ xem được',
                style: textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ExploreToolbar extends StatelessWidget {
  const _ExploreToolbar({
    required this.tab,
    required this.controller,
    required this.notifier,
    required this.animDuration,
  });

  final ExploreTabState tab;
  final CodeEditorController? controller;
  final ExploreWorkbenchNotifier notifier;
  final Duration animDuration;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final isMac = defaultTargetPlatform == TargetPlatform.macOS;
    final mod = isMac ? 'Cmd' : 'Ctrl';

    Widget buildContent() {
      final ctrl = controller;
      final isReady = tab.loadStatus == ExploreTabLoadStatus.ready;
      final isEditable = isReady && !tab.isReadOnlyViewer && ctrl != null;
      final inEditMode = isEditable && tab.viewMode == ExploreTabViewMode.edit;
      final canSave =
          isEditable && !tab.isBusy && (ctrl.isDirty || tab.isDeletedOnServer);

      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!tab.isReadOnlyViewer) ...[
            Tooltip(
              message: tab.isSaving ? 'Đang lưu…' : 'Lưu ($mod+S)',
              child: SizedBox(
                height: 26,
                child: FilledButton.tonal(
                  key: const Key('explore-save-button'),
                  onPressed: canSave
                      ? () => _saveExploreTab(context, tab, notifier)
                      : null,
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    minimumSize: const Size(0, 26),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: AnimatedSwitcher(
                    duration: animDuration,
                    child: tab.isSaving
                        ? Row(
                            key: const ValueKey('save-busy'),
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              ThrottledSpinner(
                                size: 12,
                                strokeWidth: 1.7,
                                color: scheme.primary,
                              ),
                              const SizedBox(width: 6),
                              const Text(
                                'Đang lưu…',
                                style: TextStyle(fontSize: 12),
                              ),
                            ],
                          )
                        : const Row(
                            key: ValueKey('save-idle'),
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.save_outlined, size: 14),
                              SizedBox(width: 5),
                              Text('Lưu', style: TextStyle(fontSize: 12)),
                            ],
                          ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
            _ToolbarIconButton(
              key: const Key('explore-undo-button'),
              tooltip: 'Hoàn tác ($mod+Z)',
              icon: Icons.undo_rounded,
              onPressed: (inEditMode && ctrl.canUndo) ? ctrl.undo : null,
            ),
            _ToolbarIconButton(
              key: const Key('explore-redo-button'),
              tooltip: 'Làm lại ($mod+Shift+Z)',
              icon: Icons.redo_rounded,
              onPressed: (inEditMode && ctrl.canRedo) ? ctrl.redo : null,
            ),
            _ToolbarIconButton(
              key: const Key('explore-find-button'),
              tooltip: 'Tìm kiếm ($mod+F)',
              icon: Icons.search_rounded,
              onPressed: inEditMode ? () => ctrl.showFind() : null,
            ),
            _ToolbarIconButton(
              key: const Key('explore-goto-button'),
              tooltip: 'Tới dòng ($mod+G)',
              icon: Icons.format_list_numbered_rounded,
              onPressed: inEditMode ? ctrl.showGoToLine : null,
            ),
            Container(
              width: 1,
              height: 16,
              margin: const EdgeInsets.symmetric(horizontal: 6),
              color: scheme.outlineVariant,
            ),
          ],
          if (!tab.isDetachedDraft)
            _ModeSegmentedBar(
              tab: tab,
              animDuration: animDuration,
              onSelectMode: (mode) => notifier.setViewMode(tab.path, mode),
            ),
        ],
      );
    }

    return Container(
      key: const Key('explore-toolbar'),
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        border: Border(
          bottom: BorderSide(color: scheme.outlineVariant, width: 0.8),
        ),
      ),
      child: Align(
        alignment: Alignment.centerLeft,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: controller != null
              ? _SafeListenableBuilder(
                  listenable: controller!,
                  builder: (_) => buildContent(),
                )
              : buildContent(),
        ),
      ),
    );
  }
}

class _ToolbarIconButton extends StatelessWidget {
  const _ToolbarIconButton({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.onPressed,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final enabled = onPressed != null;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(6),
        child: Padding(
          padding: const EdgeInsets.all(5),
          child: Icon(
            icon,
            size: 16,
            color: enabled
                ? scheme.onSurface
                : scheme.onSurfaceVariant.withValues(alpha: 0.38),
          ),
        ),
      ),
    );
  }
}

class _ModeSegmentedBar extends StatelessWidget {
  const _ModeSegmentedBar({
    required this.tab,
    required this.animDuration,
    required this.onSelectMode,
  });

  final ExploreTabState tab;
  final Duration animDuration;
  final ValueChanged<ExploreTabViewMode> onSelectMode;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    if (tab.isReadOnlyViewer) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.visibility_outlined,
            size: 14,
            color: scheme.onSurfaceVariant,
          ),
          const SizedBox(width: 6),
          Text(
            'Chỉ xem',
            style: textTheme.labelMedium?.copyWith(
              color: scheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      );
    }

    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: scheme.outlineVariant, width: 0.7),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final mode in ExploreTabViewMode.values)
            _ModeSegmentChip(
              key: ValueKey('explore-mode:${mode.name}'),
              label: mode.label,
              selected: tab.viewMode == mode,
              animDuration: animDuration,
              onTap: () => onSelectMode(mode),
            ),
        ],
      ),
    );
  }
}

class _ModeSegmentChip extends StatelessWidget {
  const _ModeSegmentChip({
    super.key,
    required this.label,
    required this.selected,
    required this.animDuration,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final Duration animDuration;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(5),
      child: AnimatedContainer(
        duration: animDuration,
        curve: Curves.easeOutCubic,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: selected ? scheme.primary : Colors.transparent,
          borderRadius: BorderRadius.circular(5),
        ),
        child: Text(
          label,
          style: textTheme.labelSmall?.copyWith(
            color: selected ? scheme.onPrimary : scheme.onSurfaceVariant,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          ),
        ),
      ),
    );
  }
}

Future<void> _saveExploreTab(
  BuildContext context,
  ExploreTabState tab,
  ExploreWorkbenchNotifier notifier,
) async {
  if (tab.isDetachedDraft || tab.wasRecreatedOnServer) {
    await _saveExploreTabAs(context, tab, notifier);
  } else {
    await notifier.saveTab(tab.path, tabId: tab.id);
  }
}

Future<void> _saveExploreTabAs(
  BuildContext context,
  ExploreTabState tab,
  ExploreWorkbenchNotifier notifier, {
  bool closeAfterSave = false,
}) async {
  String name = '';
  final selected = await showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Lưu thành tệp mới'),
      content: TextField(
        key: const Key('explore-save-as-name'),
        autofocus: true,
        decoration: const InputDecoration(labelText: 'Tên tệp mới'),
        onChanged: (value) => name = value,
        onSubmitted: (value) => Navigator.of(context).pop(value),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Hủy'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(name),
          child: const Text('Lưu'),
        ),
      ],
    ),
  );
  if (!context.mounted || selected == null) return;
  await notifier.saveTab(
    tab.path,
    newName: selected,
    closeAfterSave: closeAfterSave,
    tabId: tab.id,
  );
}

class _ExploreBanners extends StatelessWidget {
  const _ExploreBanners({
    required this.tab,
    required this.notifier,
    required this.animDuration,
    required this.onCloseTab,
  });

  final ExploreTabState tab;
  final ExploreWorkbenchNotifier notifier;
  final Duration animDuration;
  final VoidCallback onCloseTab;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;

    Widget? primaryBanner;
    if (tab.wasRecreatedOnServer) {
      primaryBanner = _InlineStatusBanner(
        key: const ValueKey('banner-recreated'),
        icon: Icons.warning_amber_rounded,
        accentColor: status.warning,
        backgroundColor: status.warning.withValues(alpha: 0.14),
        message: 'Tệp đã được tạo lại bên ngoài',
        actions: [
          FilledButton.tonal(
            key: const Key('explore-recreated-reload'),
            onPressed: tab.isBusy ? null : () => notifier.reloadTab(tab.path),
            style: _compactBannerButtonStyle(),
            child: Text(tab.isReloading ? 'Đang tải…' : 'Tải bản máy chủ'),
          ),
          TextButton(
            key: const Key('explore-recreated-save-as'),
            onPressed: tab.isBusy
                ? null
                : () => _saveExploreTabAs(context, tab, notifier),
            style: _compactBannerButtonStyle(),
            child: const Text('Giữ tab, chọn tên khác'),
          ),
        ],
      );
    } else if (tab.isDeletedOnServer) {
      primaryBanner = _InlineStatusBanner(
        key: const ValueKey('banner-deleted'),
        icon: Icons.delete_outline_rounded,
        accentColor: scheme.error,
        backgroundColor: scheme.errorContainer.withValues(alpha: 0.45),
        message: tab.isDetachedDraft
            ? 'Bản nháp của tệp đã xóa'
            : 'Tệp đã bị xóa',
        actions: [
          if (tab.canEdit)
            FilledButton.tonal(
              key: const Key('explore-deleted-save-as-new'),
              onPressed: tab.isBusy
                  ? null
                  : () => _saveExploreTab(context, tab, notifier),
              style: _compactBannerButtonStyle(),
              child: tab.isSaving
                  ? Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ThrottledSpinner(
                          size: 11,
                          strokeWidth: 1.6,
                          color: scheme.primary,
                        ),
                        const SizedBox(width: 6),
                        const Text('Đang lưu…'),
                      ],
                    )
                  : Text(
                      tab.isDetachedDraft
                          ? 'Lưu thành tệp mới'
                          : 'Lưu lại thành tệp mới',
                    ),
            ),
          Tooltip(
            message: _closeTabTooltip(tab),
            child: TextButton(
              key: const Key('explore-deleted-close'),
              onPressed: tab.isBusy ? null : onCloseTab,
              style: _compactBannerButtonStyle(),
              child: const Text('Đóng tab'),
            ),
          ),
        ],
      );
    } else if (tab.hasConflict) {
      primaryBanner = _InlineStatusBanner(
        key: const ValueKey('banner-conflict'),
        icon: Icons.warning_amber_rounded,
        accentColor: status.warning,
        backgroundColor: status.warning.withValues(alpha: 0.14),
        message: 'Tệp đã đổi trên máy chủ',
        actions: [
          FilledButton.tonal(
            key: const Key('explore-conflict-reload'),
            onPressed: (tab.isReloading || tab.isSaving)
                ? null
                : () => notifier.reloadTab(tab.path),
            style: _compactBannerButtonStyle(),
            child: tab.isReloading
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ThrottledSpinner(
                        size: 11,
                        strokeWidth: 1.6,
                        color: scheme.primary,
                      ),
                      const SizedBox(width: 6),
                      const Text('Đang tải…'),
                    ],
                  )
                : const Text('Tải lại bản máy chủ'),
          ),
          OutlinedButton(
            key: const Key('explore-conflict-overwrite'),
            onPressed: (tab.isSaving || tab.isReloading)
                ? null
                : () => notifier.saveTab(tab.path, forceOverwrite: true),
            style: _compactBannerButtonStyle(),
            child: const Text('Ghi đè'),
          ),
          TextButton(
            key: const Key('explore-conflict-diff'),
            onPressed: () =>
                notifier.setViewMode(tab.path, ExploreTabViewMode.diff),
            style: _compactBannerButtonStyle(),
            child: const Text('Xem thay đổi'),
          ),
        ],
      );
    } else if (tab.isReadOnlyViewer &&
        tab.loadStatus == ExploreTabLoadStatus.ready) {
      primaryBanner = _InlineStatusBanner(
        key: const ValueKey('banner-readonly'),
        icon: Icons.lock_outline_rounded,
        accentColor: scheme.primary,
        backgroundColor: scheme.surfaceContainerHigh,
        message: tab.readOnlyReason ?? 'Tệp này chỉ xem được',
        actions: const [],
      );
    }

    final errorBanner = tab.saveError == null
        ? null
        : _InlineStatusBanner(
            key: const ValueKey('banner-save-error'),
            icon: Icons.error_outline_rounded,
            accentColor: scheme.error,
            backgroundColor: scheme.errorContainer.withValues(alpha: 0.45),
            message: 'Không lưu được: ${tab.saveError}',
            actions: [
              FilledButton.tonal(
                key: const Key('explore-save-retry'),
                onPressed: tab.isBusy
                    ? null
                    : () => _saveExploreTab(context, tab, notifier),
                style: _compactBannerButtonStyle(),
                child: const Text('Thử lại'),
              ),
              IconButton(
                tooltip: 'Đóng thông báo',
                visualDensity: VisualDensity.compact,
                iconSize: 15,
                onPressed: () => notifier.dismissSaveError(tab.path),
                icon: Icon(Icons.close_rounded, color: scheme.onSurfaceVariant),
              ),
            ],
          );

    final Widget? infoBanner = tab.infoNotice != null
        ? _InlineStatusBanner(
            key: ValueKey('banner-info:${tab.infoNotice}'),
            icon: tab.infoIsWarning
                ? Icons.warning_amber_rounded
                : Icons.info_outline_rounded,
            accentColor: tab.infoIsWarning ? status.warning : scheme.primary,
            backgroundColor:
                (tab.infoIsWarning ? status.warning : scheme.primary)
                    .withValues(alpha: 0.12),
            message: tab.infoNotice!,
            actions: [
              IconButton(
                tooltip: 'Đóng thông báo',
                visualDensity: VisualDensity.compact,
                iconSize: 15,
                onPressed: () => notifier.dismissInfoNotice(tab.path),
                icon: Icon(Icons.close_rounded, color: scheme.onSurfaceVariant),
              ),
            ],
          )
        : null;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _MotionAnimatedSize(
          duration: animDuration,
          alignment: Alignment.topCenter,
          child: AnimatedSwitcher(
            duration: animDuration,
            child:
                primaryBanner ??
                const SizedBox.shrink(key: ValueKey('no-primary')),
          ),
        ),
        _MotionAnimatedSize(
          duration: animDuration,
          alignment: Alignment.topCenter,
          child: AnimatedSwitcher(
            duration: animDuration,
            child:
                errorBanner ?? const SizedBox.shrink(key: ValueKey('no-error')),
          ),
        ),
        _MotionAnimatedSize(
          duration: animDuration,
          alignment: Alignment.topCenter,
          child: AnimatedSwitcher(
            duration: animDuration,
            child:
                infoBanner ?? const SizedBox.shrink(key: ValueKey('no-info')),
          ),
        ),
      ],
    );
  }

  static ButtonStyle _compactBannerButtonStyle() {
    return ButtonStyle(
      visualDensity: VisualDensity.compact,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      padding: const WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      ),
      minimumSize: const WidgetStatePropertyAll(Size(0, 26)),
      textStyle: const WidgetStatePropertyAll(
        TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
      ),
    );
  }
}

class _InlineStatusBanner extends StatelessWidget {
  const _InlineStatusBanner({
    super.key,
    required this.icon,
    required this.accentColor,
    required this.backgroundColor,
    required this.message,
    required this.actions,
  });

  final IconData icon;
  final Color accentColor;
  final Color backgroundColor;
  final String message;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: backgroundColor,
        border: Border(
          bottom: BorderSide(
            color: accentColor.withValues(alpha: 0.45),
            width: 0.8,
          ),
        ),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        alignment: WrapAlignment.spaceBetween,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: accentColor),
              const SizedBox(width: 7),
              Flexible(
                child: Text(
                  message,
                  style: textTheme.labelMedium?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          if (actions.isNotEmpty)
            Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: actions,
            ),
        ],
      ),
    );
  }
}

class _ExploreStatusBar extends StatelessWidget {
  const _ExploreStatusBar({
    required this.tab,
    required this.controller,
    required this.animDuration,
  });

  final ExploreTabState tab;
  final CodeEditorController? controller;
  final Duration animDuration;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final textTheme = Theme.of(context).textTheme;
    final language = detectCodeLanguage(tab.filePath);

    Widget buildRow() {
      final ctrl = controller;
      final isDirty = ctrl?.isDirty ?? tab.isDirty;

      final (
        String statusLabel,
        Color statusColor,
        String statusKey,
      ) = tab.isReadOnlyViewer
          ? ('Chỉ xem', scheme.onSurfaceVariant, 'readonly')
          : tab.isDeletedOnServer
          ? ('Đã bị xóa', scheme.error, 'deleted')
          : tab.isSaving
          ? ('Đang lưu…', scheme.primary, 'saving')
          : isDirty
          ? ('Chưa lưu', status.warning, 'dirty')
          : ('Đã lưu', status.success, 'saved');

      return Row(
        children: [
          if (!tab.isReadOnlyViewer && ctrl != null) ...[
            Text(
              'Dòng ${ctrl.cursorLine}:${ctrl.cursorColumn}',
              key: const Key('explore-status-cursor'),
              style: textTheme.labelSmall?.copyWith(
                fontFamily: 'monospace',
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: 12),
            Text(
              ctrl.lineEndingLabel,
              key: const Key('explore-status-eol'),
              style: textTheme.labelSmall?.copyWith(
                fontFamily: 'monospace',
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: 12),
          ],
          Flexible(
            child: Text(
              language.displayName,
              key: const Key('explore-status-language'),
              overflow: TextOverflow.ellipsis,
              style: textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ),
          const Spacer(),
          AnimatedSwitcher(
            duration: animDuration,
            child: Text(
              statusLabel,
              key: ValueKey('explore-status-state:$statusKey'),
              style: textTheme.labelSmall?.copyWith(
                color: statusColor,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      );
    }

    return Container(
      key: const Key('explore-status-bar'),
      height: 26,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        border: Border(
          top: BorderSide(color: scheme.outlineVariant, width: 0.8),
        ),
      ),
      child: controller != null
          ? _SafeListenableBuilder(
              listenable: controller!,
              builder: (_) => buildRow(),
            )
          : buildRow(),
    );
  }
}

/// Thay cho [AnimatedSize] khi `duration == Duration.zero` (chế độ giảm chuyển động)
/// để tránh lỗi `RenderAnimatedSize` tự đánh dấu `markNeedsLayout` trong `performLayout`.
class _MotionAnimatedSize extends StatelessWidget {
  const _MotionAnimatedSize({
    required this.duration,
    required this.alignment,
    required this.child,
  });

  final Duration duration;
  final AlignmentGeometry alignment;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (duration == Duration.zero) return child;
    return AnimatedSize(
      duration: duration,
      curve: Curves.easeOutCubic,
      alignment: alignment,
      child: child,
    );
  }
}

/// Tương đương [ListenableBuilder] nhưng trì hoãn `setState` sang cuối khung hình nếu
/// `notifyListeners()` bị phát đồng bộ ngay giữa pha build (ví dụ khi `re_editor` gắn delegate).
class _SafeListenableBuilder extends StatefulWidget {
  const _SafeListenableBuilder({
    required this.listenable,
    required this.builder,
  });

  final Listenable listenable;
  final WidgetBuilder builder;

  @override
  State<_SafeListenableBuilder> createState() => _SafeListenableBuilderState();
}

class _SafeListenableBuilderState extends State<_SafeListenableBuilder> {
  bool _postFrameScheduled = false;

  @override
  void initState() {
    super.initState();
    widget.listenable.addListener(_onChanged);
  }

  @override
  void didUpdateWidget(covariant _SafeListenableBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.listenable != widget.listenable) {
      oldWidget.listenable.removeListener(_onChanged);
      widget.listenable.addListener(_onChanged);
    }
  }

  @override
  void dispose() {
    widget.listenable.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (!mounted) return;
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks) {
      if (_postFrameScheduled) return;
      _postFrameScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _postFrameScheduled = false;
        if (mounted) setState(() {});
      });
      return;
    }
    setState(() {});
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

String _closeTabTooltip(ExploreTabState tab) {
  if (tab.isSaving) return 'Không thể đóng khi đang lưu';
  if (tab.isReloading) return 'Không thể đóng khi đang tải lại';
  return 'Đóng tab';
}

IconData _exploreFileIcon(String name) {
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

/// Thanh tab desktop hiển thị trạng thái lưu/bẩn/đã xóa và vô hiệu hóa rõ ràng
/// nút đóng (kèm tooltip 'Không thể đóng khi đang lưu') khi tab đang bận.
class _ExploreDesktopTabBar extends StatefulWidget {
  const _ExploreDesktopTabBar({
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
  State<_ExploreDesktopTabBar> createState() => _ExploreDesktopTabBarState();
}

class _ExploreDesktopTabBarState extends State<_ExploreDesktopTabBar> {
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
                      _ExploreDesktopTabItem(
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

class _ExploreDesktopTabItem extends StatefulWidget {
  const _ExploreDesktopTabItem({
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
  State<_ExploreDesktopTabItem> createState() => _ExploreDesktopTabItemState();
}

class _ExploreDesktopTabItemState extends State<_ExploreDesktopTabItem> {
  bool _hovered = false;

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
          if (event.buttons == kMiddleMouseButton && !tab.isBusy) {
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
                  Icon(_exploreFileIcon(tab.name), size: 14, color: iconColor),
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
                    message: _closeTabTooltip(tab),
                    child: InkWell(
                      key: ValueKey('explore-tab-close:${tab.path}'),
                      onTap: tab.isBusy ? null : widget.onClose,
                      borderRadius: BorderRadius.circular(4),
                      child: Padding(
                        padding: const EdgeInsets.all(3),
                        child: Icon(
                          Icons.close_rounded,
                          size: 13,
                          color: tab.isBusy
                              ? scheme.onSurfaceVariant.withValues(alpha: 0.28)
                              : ((isActive || _hovered)
                                    ? scheme.onSurfaceVariant
                                    : scheme.onSurfaceVariant.withValues(
                                        alpha: 0.55,
                                      )),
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
