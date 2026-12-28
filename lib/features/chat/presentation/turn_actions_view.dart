import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/widgets/glass_scaffold.dart';
import 'package:muop_agent/core/widgets/token_pair_chips.dart';
import 'package:muop_agent/features/chat/domain/turn_actions.dart';
import 'package:muop_agent/features/chat/presentation/chat_image_thumbs.dart';
import 'package:muop_agent/features/chat/presentation/turn_action_presenter.dart';

enum _TurnActionFilter { all, tools, thinking, text }

/// Điểm mở thống nhất cho giao diện **Actions của phản hồi** (dùng chung mọi AI model:
/// Claude Code, Antigravity/agy, Codex):
/// - Mobile (`width < 760`): push trang riêng [TurnActionsScreen] (không dạng modal).
/// - Desktop (`width >= 760`): mở Dialog căn giữa rộng rãi dùng chung [TurnActionsView].
Future<void> showTurnActionsView(
  BuildContext context, {
  required List<TurnAction> actions,
  required ValueChanged<TurnAction> onTapAction,
  String baseUrl = '',
  ValueChanged<String>? onDownloadFile,
  String? modelLabel,
  int inputTokens = 0,
  int outputTokens = 0,
  int cacheTokens = 0,
}) {
  final size = MediaQuery.sizeOf(context);
  final isMobile = size.width < 760;

  if (isMobile) {
    return Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (pageCtx) => TurnActionsScreen(
          actions: actions,
          baseUrl: baseUrl,
          modelLabel: modelLabel,
          inputTokens: inputTokens,
          outputTokens: outputTokens,
          cacheTokens: cacheTokens,
          onTapAction: onTapAction,
          onDownloadFile: onDownloadFile,
        ),
      ),
    );
  }

  final scheme = Theme.of(context).colorScheme;
  final textTheme = Theme.of(context).textTheme;
  final hasTokens = inputTokens > 0 || outputTokens > 0;

  return showDialog<void>(
    context: context,
    builder: (dialogCtx) {
      return Dialog(
        key: const Key('turn-actions-dialog'),
        backgroundColor: scheme.surfaceContainer,
        surfaceTintColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: 0.75),
            width: 0.9,
          ),
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: 780,
            maxHeight: size.height * 0.86,
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 14, 12, 12),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(7),
                        decoration: BoxDecoration(
                          color: scheme.primary.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(
                          Icons.auto_awesome_outlined,
                          size: 18,
                          color: scheme.primary,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              'Actions của phản hồi',
                              style: textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.w700,
                                letterSpacing: -0.2,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              [
                                turnActionsLabel(actions.length),
                                if (modelLabel != null && modelLabel.isNotEmpty)
                                  modelLabel,
                              ].join(' · '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.labelSmall?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (hasTokens) ...[
                        const SizedBox(width: 8),
                        TokenPairChips(
                          inputTokens: inputTokens,
                          outputTokens: outputTokens,
                          cacheTokens: cacheTokens,
                          tooltipPrefix: 'Phản hồi AI',
                        ),
                      ],
                      const SizedBox(width: 4),
                      IconButton(
                        tooltip: 'Đóng',
                        icon: const Icon(Icons.close_rounded, size: 20),
                        onPressed: () => Navigator.of(dialogCtx).pop(),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: TurnActionsView(
                    actions: actions,
                    baseUrl: baseUrl,
                    onTapAction: onTapAction,
                    onDownloadFile: onDownloadFile,
                    padding: const EdgeInsets.fromLTRB(18, 12, 18, 20),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

/// Trang riêng cho Actions trên mobile (đẩy lên bằng [Navigator.push], khung [GlassScreenScaffold]).
class TurnActionsScreen extends StatelessWidget {
  const TurnActionsScreen({
    super.key,
    required this.actions,
    required this.onTapAction,
    this.baseUrl = '',
    this.onDownloadFile,
    this.modelLabel,
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.cacheTokens = 0,
  });

  final List<TurnAction> actions;
  final ValueChanged<TurnAction> onTapAction;
  final String baseUrl;
  final ValueChanged<String>? onDownloadFile;
  final String? modelLabel;
  final int inputTokens;
  final int outputTokens;
  final int cacheTokens;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final hasTokens = inputTokens > 0 || outputTokens > 0;
    final hasModel = modelLabel != null && modelLabel!.isNotEmpty;

    return GlassScreenScaffold(
      key: const Key('turn-actions-screen'),
      titleWidget: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'Actions của phản hồi',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w700,
              letterSpacing: -0.2,
            ),
          ),
          Text(
            turnActionsLabel(actions.length),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: textTheme.labelSmall?.copyWith(
              color: scheme.onSurfaceVariant,
              fontSize: 11,
            ),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: TurnActionsView(
          actions: actions,
          baseUrl: baseUrl,
          onTapAction: onTapAction,
          onDownloadFile: onDownloadFile,
          headerExtra: (hasModel || hasTokens)
              ? _TurnActionsSummaryStrip(
                  modelLabel: modelLabel,
                  inputTokens: inputTokens,
                  outputTokens: outputTokens,
                  cacheTokens: cacheTokens,
                )
              : null,
        ),
      ),
    );
  }
}

class _TurnActionsSummaryStrip extends StatelessWidget {
  const _TurnActionsSummaryStrip({
    required this.modelLabel,
    required this.inputTokens,
    required this.outputTokens,
    required this.cacheTokens,
  });

  final String? modelLabel;
  final int inputTokens;
  final int outputTokens;
  final int cacheTokens;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final hasModel = modelLabel != null && modelLabel!.isNotEmpty;
    final hasTokens = inputTokens > 0 || outputTokens > 0;
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (hasModel)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: scheme.outlineVariant.withValues(alpha: 0.7),
                  width: 0.85,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.memory_rounded,
                    size: 13,
                    color: scheme.primary,
                  ),
                  const SizedBox(width: 5),
                  Flexible(
                    child: Text(
                      modelLabel!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (hasTokens)
            TokenPairChips(
              inputTokens: inputTokens,
              outputTokens: outputTokens,
              cacheTokens: cacheTokens,
              tooltipPrefix: 'Phản hồi AI',
            ),
        ],
      ),
    );
  }
}

/// Danh sách Actions hợp nhất cho mọi AI model (Claude, Agy, Codex) — dùng chung
/// cho Chat Canvas (page mobile / dialog desktop) và tab Actions của Sub-agent.
class TurnActionsView extends StatefulWidget {
  const TurnActionsView({
    super.key,
    required this.actions,
    required this.onTapAction,
    this.baseUrl = '',
    this.onDownloadFile,
    this.scrollController,
    this.initialNewestFirst = false,
    this.listKey,
    this.truncationNotice,
    this.emptyMessage = 'Chưa có action nào trong phản hồi này.',
    this.padding = const EdgeInsets.fromLTRB(16, 10, 16, 24),
    this.headerExtra,
  });

  final List<TurnAction> actions;
  final ValueChanged<TurnAction> onTapAction;
  final String baseUrl;
  final ValueChanged<String>? onDownloadFile;
  final ScrollController? scrollController;
  final bool initialNewestFirst;
  final Key? listKey;
  final String? truncationNotice;
  final String emptyMessage;
  final EdgeInsetsGeometry padding;
  final Widget? headerExtra;

  @override
  State<TurnActionsView> createState() => _TurnActionsViewState();
}

class _TurnActionsViewState extends State<TurnActionsView> {
  _TurnActionFilter _filter = _TurnActionFilter.all;
  late bool _newestFirst;
  final TextEditingController _searchController = TextEditingController();
  String _query = '';

  @override
  void initState() {
    super.initState();
    _newestFirst = widget.initialNewestFirst;
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  bool _matchesFilter(TurnAction action) {
    switch (_filter) {
      case _TurnActionFilter.all:
        return true;
      case _TurnActionFilter.tools:
        return action.kind == TurnActionKind.tool;
      case _TurnActionFilter.thinking:
        return action.kind == TurnActionKind.thinking;
      case _TurnActionFilter.text:
        return action.kind == TurnActionKind.text ||
            action.kind == TurnActionKind.system;
    }
  }

  bool _matchesQuery(TurnAction action, TurnActionPresentation visual) {
    if (_query.isEmpty) return true;
    final needle = _query.toLowerCase();
    return visual.verb.toLowerCase().contains(needle) ||
        visual.title.toLowerCase().contains(needle) ||
        visual.subtitle.toLowerCase().contains(needle) ||
        (action.toolCall?.name.toLowerCase().contains(needle) ?? false) ||
        '#${action.step.stepIndex}'.contains(needle);
  }

  void _resetFilters() {
    _searchController.clear();
    setState(() {
      _filter = _TurnActionFilter.all;
      _query = '';
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final all = widget.actions;

    var toolCount = 0;
    var thinkingCount = 0;
    var textCount = 0;
    for (final a in all) {
      switch (a.kind) {
        case TurnActionKind.tool:
          toolCount++;
        case TurnActionKind.thinking:
          thinkingCount++;
        case TurnActionKind.text:
        case TurnActionKind.system:
          textCount++;
        case TurnActionKind.other:
          break;
      }
    }

    final items = <({TurnAction action, TurnActionPresentation visual})>[];
    for (final a in all) {
      if (!_matchesFilter(a)) continue;
      final visual = describeTurnAction(context, a);
      if (!_matchesQuery(a, visual)) continue;
      items.add((action: a, visual: visual));
    }
    final ordered = _newestFirst ? items.reversed.toList() : items;
    final showSearch = all.length >= 6 || _query.isNotEmpty;
    final hasActiveFilter = _filter != _TurnActionFilter.all || _query.isNotEmpty;

    return ListView.builder(
      key: widget.listKey ?? const Key('turn-actions-list'),
      controller: widget.scrollController,
      padding: widget.padding,
      itemCount: ordered.isEmpty ? 2 : ordered.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ?widget.headerExtra,
              if (showSearch) ...[
                _ActionSearchField(
                  controller: _searchController,
                  query: _query,
                  onChanged: (value) => setState(() => _query = value.trim()),
                  onClear: () {
                    _searchController.clear();
                    setState(() => _query = '');
                  },
                ),
                const SizedBox(height: 8),
              ],
              Row(
                children: [
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          _FilterChipPill(
                            label: 'Tất cả (${all.length})',
                            selected: _filter == _TurnActionFilter.all,
                            onTap: () => setState(
                              () => _filter = _TurnActionFilter.all,
                            ),
                          ),
                          const SizedBox(width: 6),
                          _FilterChipPill(
                            label: 'Công cụ ($toolCount)',
                            selected: _filter == _TurnActionFilter.tools,
                            onTap: () => setState(
                              () => _filter = _TurnActionFilter.tools,
                            ),
                          ),
                          if (thinkingCount > 0) ...[
                            const SizedBox(width: 6),
                            _FilterChipPill(
                              label: 'Suy nghĩ ($thinkingCount)',
                              selected: _filter == _TurnActionFilter.thinking,
                              onTap: () => setState(
                                () => _filter = _TurnActionFilter.thinking,
                              ),
                            ),
                          ],
                          if (textCount > 0) ...[
                            const SizedBox(width: 6),
                            _FilterChipPill(
                              label: 'Phản hồi ($textCount)',
                              selected: _filter == _TurnActionFilter.text,
                              onTap: () => setState(
                                () => _filter = _TurnActionFilter.text,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  _OrderTogglePill(
                    newestFirst: _newestFirst,
                    onTap: () => setState(() => _newestFirst = !_newestFirst),
                  ),
                ],
              ),
              if (widget.truncationNotice != null &&
                  widget.truncationNotice!.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  widget.truncationNotice!,
                  style: textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(height: 10),
            ],
          );
        }

        if (ordered.isEmpty) {
          return _EmptyTurnActions(
            message: all.isNotEmpty
                ? 'Không có hành động nào khớp bộ lọc đang chọn.'
                : widget.emptyMessage,
            canReset: all.isNotEmpty && hasActiveFilter,
            onReset: _resetFilters,
          );
        }

        final entry = ordered[index - 1];
        return _UnifiedActionCard(
          action: entry.action,
          visual: entry.visual,
          baseUrl: widget.baseUrl,
          onTap: () => widget.onTapAction(entry.action),
          onDownloadFile: widget.onDownloadFile,
        );
      },
    );
  }
}

class _ActionSearchField extends StatelessWidget {
  const _ActionSearchField({
    required this.controller,
    required this.query,
    required this.onChanged,
    required this.onClear,
  });

  final TextEditingController controller;
  final String query;
  final ValueChanged<String> onChanged;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return SizedBox(
      height: 36,
      child: TextField(
        key: const Key('turn-actions-search'),
        controller: controller,
        onChanged: onChanged,
        style: textTheme.bodySmall?.copyWith(fontSize: 13),
        decoration: InputDecoration(
          hintText: 'Tìm công cụ, lệnh, tệp, nội dung…',
          hintStyle: textTheme.bodySmall?.copyWith(
            fontSize: 12.5,
            color: scheme.onSurfaceVariant.withValues(alpha: 0.78),
          ),
          prefixIcon: Icon(
            Icons.search_rounded,
            size: 16,
            color: scheme.onSurfaceVariant,
          ),
          prefixIconConstraints: const BoxConstraints(minWidth: 34),
          suffixIcon: query.isEmpty
              ? null
              : IconButton(
                  tooltip: 'Xóa từ khóa',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 32),
                  icon: Icon(
                    Icons.close_rounded,
                    size: 15,
                    color: scheme.onSurfaceVariant,
                  ),
                  onPressed: onClear,
                ),
          filled: true,
          fillColor: scheme.surfaceContainerHigh,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 8,
          ),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(11),
            borderSide: BorderSide(
              color: scheme.outlineVariant.withValues(alpha: 0.7),
              width: 0.85,
            ),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(11),
            borderSide: BorderSide(
              color: scheme.outlineVariant.withValues(alpha: 0.7),
              width: 0.85,
            ),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(11),
            borderSide: BorderSide(color: scheme.primary, width: 1.1),
          ),
        ),
      ),
    );
  }
}

class _FilterChipPill extends StatelessWidget {
  const _FilterChipPill({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: selected
              ? scheme.primaryContainer
              : scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected
                ? scheme.primary.withValues(alpha: 0.6)
                : scheme.outlineVariant.withValues(alpha: 0.55),
            width: 0.85,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w600,
            color: selected
                ? scheme.onPrimaryContainer
                : scheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

class _OrderTogglePill extends StatelessWidget {
  const _OrderTogglePill({required this.newestFirst, required this.onTap});

  final bool newestFirst;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Tooltip(
      message: newestFirst
          ? 'Đang xem mới nhất trước (bấm để xem từ đầu)'
          : 'Đang xem từ đầu (bấm để xem mới nhất trước)',
      child: InkWell(
        key: const Key('turn-actions-order-toggle'),
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerHigh,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: scheme.outlineVariant.withValues(alpha: 0.6),
              width: 0.85,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                newestFirst ? Icons.south_rounded : Icons.north_rounded,
                size: 13,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 4),
              Text(
                newestFirst ? 'Mới nhất' : 'Từ đầu',
                style: textTheme.labelSmall?.copyWith(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EmptyTurnActions extends StatelessWidget {
  const _EmptyTurnActions({
    required this.message,
    required this.canReset,
    required this.onReset,
  });

  final String message;
  final bool canReset;
  final VoidCallback onReset;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 32, horizontal: 16),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.auto_awesome_outlined,
              size: 28,
              color: scheme.onSurfaceVariant.withValues(alpha: 0.6),
            ),
            const SizedBox(height: 10),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: scheme.onSurfaceVariant),
            ),
            if (canReset) ...[
              const SizedBox(height: 12),
              FilledButton.tonal(
                onPressed: onReset,
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                child: const Text('Xóa bộ lọc'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _UnifiedActionCard extends StatelessWidget {
  const _UnifiedActionCard({
    required this.action,
    required this.visual,
    required this.baseUrl,
    required this.onTap,
    required this.onDownloadFile,
  });

  final TurnAction action;
  final TurnActionPresentation visual;
  final String baseUrl;
  final VoidCallback onTap;
  final ValueChanged<String>? onDownloadFile;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final local = action.step.createdAt.toLocal();
    final clock =
        '${local.hour.toString().padLeft(2, '0')}:'
        '${local.minute.toString().padLeft(2, '0')}:'
        '${local.second.toString().padLeft(2, '0')}';

    final downloadPath = visual.downloadablePath;
    final canDownload = downloadPath != null && onDownloadFile != null;
    final actionKey = ValueKey(
      'turn-action-${action.step.stepIndex}-'
      '${action.kind.name}-${action.toolCall?.name ?? ''}',
    );

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: scheme.surfaceContainerHigh,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: 0.65),
            width: 0.85,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: actionKey,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      margin: const EdgeInsets.only(top: 1),
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        color: visual.accentColor.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Icon(
                        visual.icon,
                        size: 15,
                        color: visual.accentColor,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6.5,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: visual.accentColor.withValues(
                                    alpha: 0.14,
                                  ),
                                  borderRadius: BorderRadius.circular(5.5),
                                ),
                                child: Text(
                                  visual.verb,
                                  style: textTheme.labelSmall?.copyWith(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    color: visual.accentColor,
                                  ),
                                ),
                              ),
                              if (visual.statusLabel != null &&
                                  visual.statusColor != null) ...[
                                const SizedBox(width: 6),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 1.5,
                                  ),
                                  decoration: BoxDecoration(
                                    color: visual.statusColor!.withValues(
                                      alpha: 0.16,
                                    ),
                                    borderRadius: BorderRadius.circular(5),
                                  ),
                                  child: Text(
                                    visual.statusLabel!,
                                    style: textTheme.labelSmall?.copyWith(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w700,
                                      color: visual.statusColor,
                                    ),
                                  ),
                                ),
                              ],
                              const Spacer(),
                              Text(
                                '#${action.step.stepIndex} · $clock',
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 10,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                          if (visual.title.isNotEmpty) ...[
                            const SizedBox(height: 5),
                            Text(
                              visual.title,
                              maxLines: visual.monospaceTitle ? 2 : 3,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.bodySmall?.copyWith(
                                fontFamily: visual.monospaceTitle
                                    ? 'monospace'
                                    : null,
                                fontSize: visual.monospaceTitle ? 12 : 12.5,
                                fontStyle: visual.italicTitle
                                    ? FontStyle.italic
                                    : null,
                                color: visual.italicTitle
                                    ? scheme.onSurfaceVariant
                                    : scheme.onSurface,
                                height: 1.38,
                              ),
                            ),
                          ],
                          if (visual.subtitle.isNotEmpty) ...[
                            const SizedBox(height: 3),
                            Text(
                              visual.subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.labelSmall?.copyWith(
                                fontFamily: 'monospace',
                                fontSize: 10.5,
                                color: scheme.onSurfaceVariant.withValues(
                                  alpha: 0.85,
                                ),
                              ),
                            ),
                          ],
                          if (visual.resultBrief.isNotEmpty) ...[
                            const SizedBox(height: 4),
                            Text(
                              '↳ ${visual.resultBrief}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.labelSmall?.copyWith(
                                fontFamily: 'monospace',
                                fontSize: 10.5,
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (canDownload) ...[
                      const SizedBox(width: 4),
                      Tooltip(
                        message: 'Tải tệp về máy',
                        child: InkWell(
                          borderRadius: BorderRadius.circular(6),
                          onTap: () => onDownloadFile!(downloadPath),
                          child: Padding(
                            padding: const EdgeInsets.all(5),
                            child: Icon(
                              Icons.download_rounded,
                              size: 16,
                              color: scheme.primary,
                            ),
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(width: 2),
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Icon(
                        Icons.chevron_right_rounded,
                        size: 16,
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.55),
                      ),
                    ),
                  ],
                ),
                if (visual.imageUrls.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Padding(
                    padding: const EdgeInsets.only(left: 37),
                    child: ChatImageThumbs(
                      urls: visual.imageUrls,
                      baseUrl: baseUrl,
                      alignEnd: false,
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
