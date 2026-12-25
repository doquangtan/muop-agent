import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/context_usage/data/context_usage_repository.dart';
import 'package:muop_agent/features/context_usage/domain/context_usage.dart';

/// Nội dung "Cửa sổ ngữ cảnh": tổng token, thanh phân rã theo thành phần và danh sách chi tiết
/// (giống lệnh `/context`). Dùng chung cho cột bên phải trên desktop ([ContextUsagePanel]) và màn hình
/// riêng trên mobile ([ContextUsageScreen]).
///
/// Trạng thái dữ liệu chỉ đổi khi máy chủ trả lời (không cập nhật lạc quan). Bấm làm mới thì giữ dữ liệu
/// cũ trên màn hình, nút đổi sang "Đang làm mới…" cho tới khi có kết quả.
class ContextUsageView extends StatefulWidget {
  const ContextUsageView({
    super.key,
    required this.serverAddress,
    required this.conversationId,
    this.repository = const HttpContextUsageRepository(),
    this.refreshKey,
    this.unavailableReason,
    this.onClose,
    this.showHeading = true,
  });

  final String serverAddress;

  /// Null hoặc rỗng: chưa có conversation để đo (conversation mới chưa gửi tin)
  final String? conversationId;
  final ContextUsageRepository repository;

  /// Đổi giá trị (khác null) thì tải lại ngầm. Dùng để làm mới khi một lượt vừa xong, không polling.
  final Object? refreshKey;

  /// Có lý do thì không gọi máy chủ mà hiện lý do này (ví dụ conversation của máy phụ)
  final String? unavailableReason;
  final VoidCallback? onClose;

  /// `false` khi nằm trong AppBar của màn hình riêng (đã có tiêu đề)
  final bool showHeading;

  @override
  State<ContextUsageView> createState() => _ContextUsageViewState();
}

class _ContextUsageViewState extends State<ContextUsageView> {
  ContextUsage? _data;
  bool _loading = false;

  /// Tăng mỗi lần bắt đầu tải; kết quả của lần tải cũ bị bỏ (đổi conversation giữa chừng)
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant ContextUsageView old) {
    super.didUpdateWidget(old);
    if (old.conversationId != widget.conversationId ||
        old.serverAddress != widget.serverAddress ||
        old.unavailableReason != widget.unavailableReason) {
      _data = null;
      unawaited(_load());
    } else if (widget.refreshKey != null &&
        old.refreshKey != widget.refreshKey) {
      unawaited(_load(refresh: true));
    }
  }

  bool get _hasTarget =>
      (widget.conversationId ?? '').isNotEmpty &&
      (widget.unavailableReason ?? '').isEmpty;

  Future<void> _load({bool refresh = false}) async {
    final id = widget.conversationId ?? '';
    final gen = ++_generation;
    if (!_hasTarget) {
      setState(() => _loading = false);
      return;
    }
    setState(() => _loading = true);
    final result = await widget.repository.fetch(
      address: widget.serverAddress,
      conversationId: id,
      refresh: refresh,
    );
    if (!mounted || gen != _generation) return;
    setState(() {
      _data = result;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final duration = reduceMotionOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 220);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Toolbar(
          showHeading: widget.showHeading,
          busy: _loading,
          canRefresh: _hasTarget,
          onRefresh: () => unawaited(_load(refresh: true)),
          onClose: widget.onClose,
        ),
        Expanded(
          child: AnimatedSwitcher(
            duration: duration,
            child: KeyedSubtree(
              key: ValueKey(_stateKey()),
              child: _buildBody(context),
            ),
          ),
        ),
      ],
    );
  }

  String _stateKey() {
    if (!_hasTarget) return 'empty';
    final d = _data;
    if (d == null) return 'loading';
    return d.ok ? 'data' : 'error';
  }

  Widget _buildBody(BuildContext context) {
    if (!_hasTarget) {
      final reason = widget.unavailableReason;
      return _Message(
        key: const Key('context-usage-empty'),
        icon: Icons.data_usage_rounded,
        text: (reason != null && reason.isNotEmpty)
            ? reason
            : 'Chưa có conversation để đo. Gửi tin nhắn đầu tiên rồi mở lại.',
      );
    }
    final d = _data;
    if (d == null) {
      return const _Message(
        key: Key('context-usage-loading'),
        spinner: true,
        text: 'Đang đếm token của cửa sổ ngữ cảnh…',
      );
    }
    if (!d.ok) {
      return _Message(
        key: const Key('context-usage-error'),
        icon: Icons.error_outline_rounded,
        text: d.error.isEmpty ? 'Không lấy được dữ liệu context' : d.error,
        actionLabel: _loading ? 'Đang thử lại…' : 'Thử lại',
        onAction: _loading ? null : () => unawaited(_load(refresh: true)),
      );
    }
    return _UsageContent(data: d);
  }
}

class _Toolbar extends StatelessWidget {
  const _Toolbar({
    required this.showHeading,
    required this.busy,
    required this.canRefresh,
    required this.onRefresh,
    required this.onClose,
  });

  final bool showHeading;
  final bool busy;
  final bool canRefresh;
  final VoidCallback onRefresh;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 8, 4),
      child: Row(
        children: [
          Expanded(
            child: showHeading
                ? Text(
                    'Cửa sổ ngữ cảnh',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: text.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  )
                : const SizedBox.shrink(),
          ),
          if (busy)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Row(
                key: const Key('context-usage-refreshing'),
                mainAxisSize: MainAxisSize.min,
                children: [
                  const ThrottledSpinner(size: 14),
                  const SizedBox(width: 8),
                  Text(
                    'Đang làm mới…',
                    style: text.labelSmall?.copyWith(
                      color: context.scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            )
          else
            IconButton(
              key: const Key('context-usage-refresh'),
              tooltip: 'Làm mới',
              visualDensity: VisualDensity.compact,
              onPressed: canRefresh ? onRefresh : null,
              icon: const Icon(Icons.refresh_rounded, size: 19),
            ),
          if (onClose != null)
            IconButton(
              key: const Key('context-usage-close'),
              tooltip: 'Đóng',
              visualDensity: VisualDensity.compact,
              onPressed: onClose,
              icon: const Icon(Icons.close_rounded, size: 19),
            ),
        ],
      ),
    );
  }
}

class _Message extends StatelessWidget {
  const _Message({
    super.key,
    required this.text,
    this.icon,
    this.spinner = false,
    this.actionLabel,
    this.onAction,
  });

  final String text;
  final IconData? icon;
  final bool spinner;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (spinner)
              const ThrottledSpinner(size: 26, strokeWidth: 3)
            else if (icon != null)
              Icon(icon, size: 30, color: scheme.onSurfaceVariant),
            const SizedBox(height: 12),
            Text(
              text,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant, height: 1.35),
            ),
            if (actionLabel != null) ...[
              const SizedBox(height: 12),
              OutlinedButton(
                key: const Key('context-usage-retry'),
                onPressed: onAction,
                child: Text(actionLabel!),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Màu của một nhóm: theo id đã biết, còn lại lấy theo thứ tự trong bảng màu.
Color contextCategoryColor(BuildContext context, ContextCategory c, int index) {
  final s = context.scheme;
  final st = context.status;
  if (c.isFree) return s.surfaceContainerHighest;
  if (c.isBuffer) return s.outlineVariant;
  switch (c.id) {
    case 'system_prompt':
      return s.primary;
    case 'system_tools':
      return s.secondary;
    case 'mcp_instructions':
    case 'mcp_tools':
      return s.tertiary;
    case 'memory_files':
    case 'rules':
    case 'instructions':
      return st.warning;
    case 'skills':
      return st.success;
    case 'subagents':
      return s.secondary;
    case 'plugins':
      return s.tertiary;
    case 'messages':
    case 'messages_user':
      return s.inversePrimary;
    case 'messages_assistant':
      return s.tertiary;
    case 'messages_thinking':
      return s.secondary;
    case 'messages_tool_calls':
      return st.warning;
    case 'messages_tool_results':
      return st.success;
    case 'rest':
      return s.outline;
  }
  final palette = [
    s.primary,
    s.secondary,
    s.tertiary,
    st.warning,
    st.success,
    s.error,
  ];
  return palette[index % palette.length];
}

String _percent(int tokens, int max) {
  if (max <= 0) return '';
  final p = tokens * 100 / max;
  if (p > 0 && p < 0.1) return '<0,1%';
  return '${p.toStringAsFixed(1).replaceAll('.', ',')}%';
}

String _formatSourcePercent(double percent, int tokens, int maxTokens) {
  final effective = percent > 0
      ? percent
      : (maxTokens > 0 ? tokens * 100 / maxTokens : 0.0);
  if (effective <= 0) return '';
  if (effective < 0.1) return '<0,1%';
  return '${effective.toStringAsFixed(1).replaceAll('.', ',')}%';
}

/// Rút gọn đường dẫn giữ phần cuối (thư mục cha + tên file) để dễ đọc trên cột hẹp.
String _shortenPath(String path) {
  final trimmed = path.trim();
  if (trimmed.isEmpty) return '';
  final normalized = trimmed.replaceAll('\\', '/');
  final parts = normalized.split('/').where((p) => p.isNotEmpty).toList();
  if (parts.length <= 2) return trimmed;
  return '…/${parts[parts.length - 2]}/${parts.last}';
}

Color _sourceGroupColor(BuildContext context, String group) {
  final s = context.scheme;
  final st = context.status;
  return switch (group) {
    'instructions' => st.warning,
    'memory' => s.tertiary,
    'skill' => st.success,
    'mcp' => s.secondary,
    'system' => s.primary,
    'attachment' => s.error,
    'message' => s.primary,
    'file' => s.secondary,
    _ => s.outline,
  };
}

const int _kInitialSourceCount = 8;
const int _kMaxHintsCount = 5;

class _UsageContent extends StatefulWidget {
  const _UsageContent({required this.data});

  final ContextUsage data;

  @override
  State<_UsageContent> createState() => _UsageContentState();
}

class _UsageContentState extends State<_UsageContent> {
  bool _expanded = false;
  String? _highlightedSourceId;
  Timer? _highlightTimer;
  final Map<String, GlobalKey> _sourceKeys = {};
  final GlobalKey _extraSourcesKey = GlobalKey();
  final ScrollController _scrollController = ScrollController();

  @override
  void didUpdateWidget(covariant _UsageContent old) {
    super.didUpdateWidget(old);
    if (old.data.conversationId != widget.data.conversationId) {
      _expanded = false;
      _highlightedSourceId = null;
      _highlightTimer?.cancel();
      _highlightTimer = null;
      _sourceKeys.clear();
    }
  }

  @override
  void dispose() {
    _highlightTimer?.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  void _toggleExpand() {
    final collapsing = _expanded;
    double? shrinkHeight;
    if (collapsing) {
      final box =
          _extraSourcesKey.currentContext?.findRenderObject() as RenderBox?;
      if (box != null && box.hasSize && box.size.height > 0) {
        shrinkHeight = box.size.height;
      }
    }
    setState(() => _expanded = !_expanded);
    if (collapsing && shrinkHeight != null && _scrollController.hasClients) {
      final target = (_scrollController.offset - shrinkHeight).clamp(
        0.0,
        _scrollController.position.maxScrollExtent,
      );
      if (target < _scrollController.offset) {
        if (reduceMotionOf(context)) {
          _scrollController.jumpTo(target);
        } else {
          unawaited(
            _scrollController.animateTo(
              target,
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
            ),
          );
        }
      }
    }
  }

  GlobalKey _keyForSource(String id) =>
      _sourceKeys.putIfAbsent(id, GlobalKey.new);

  void _focusSource(String sourceId, List<ContextSource> activeSources) {
    final index = activeSources.indexWhere((s) => s.id == sourceId);
    if (index < 0) return;
    _highlightTimer?.cancel();
    setState(() {
      if (index >= _kInitialSourceCount && !_expanded) {
        _expanded = true;
      }
      _highlightedSourceId = sourceId;
    });
    _highlightTimer = Timer(const Duration(seconds: 2), () {
      if (!mounted) return;
      setState(() => _highlightedSourceId = null);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _sourceKeys[sourceId]?.currentContext;
      if (ctx == null) return;
      final reduceMotion = reduceMotionOf(ctx);
      unawaited(
        Scrollable.ensureVisible(
          ctx,
          duration: reduceMotion
              ? Duration.zero
              : const Duration(milliseconds: 240),
          curve: Curves.easeOutCubic,
          alignment: 0.25,
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final d = widget.data;
    final categories = d.categories;
    final used = categories.where((c) => c.isUsed && c.tokens > 0).toList();
    final others = categories
        .where((c) => !c.isUsed && !c.isDeferred && c.tokens > 0)
        .toList();
    final deferred = categories.where((c) => c.isDeferred).toList();
    final messages = d.messages;
    final activeSources = d.topSources(d.sources.length);
    final activeSourceIds = {for (final s in activeSources) s.id};
    final hints = d.hints.take(_kMaxHintsCount).toList();
    ContextSource? renderedInstructions;
    for (final s in d.sources) {
      if (s.id == 'instructions_rendered') {
        renderedInstructions = s;
        break;
      }
    }

    return ListView(
      key: const Key('context-usage-data'),
      controller: _scrollController,
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
      children: [
        _Summary(data: d),
        const SizedBox(height: 12),
        _StackedBar(categories: [...used, ...others], maxTokens: d.maxTokens),
        if (hints.isNotEmpty) ...[
          const SizedBox(height: 12),
          _HintsBlock(
            hints: hints,
            activeSourceIds: activeSourceIds,
            onTapSource: (id) => _focusSource(id, activeSources),
          ),
        ],
        if (activeSources.isNotEmpty) ...[
          const SizedBox(height: 14),
          _SourcesBlock(
            sources: activeSources,
            maxTokens: d.maxTokens,
            expanded: _expanded,
            highlightedSourceId: _highlightedSourceId,
            keyForSource: _keyForSource,
            extraSourcesKey: _extraSourcesKey,
            onToggleExpand: _toggleExpand,
          ),
        ] else if (d.estimated && d.sources.isEmpty) ...[
          const SizedBox(height: 12),
          const _EstimatedSourcesNotice(),
        ],
        const SizedBox(height: 14),
        for (final c in used)
          _CategoryRow(
            category: c,
            color: contextCategoryColor(context, c, categories.indexOf(c)),
            maxTokens: d.maxTokens,
          ),
        for (final c in others)
          _CategoryRow(
            category: c,
            color: contextCategoryColor(context, c, categories.indexOf(c)),
            maxTokens: d.maxTokens,
            muted: true,
          ),
        if (deferred.isNotEmpty) ...[
          const SizedBox(height: 10),
          _SubHeading(
            'Chưa nạp vào context (nạp khi cần)',
            key: const Key('context-deferred-heading'),
          ),
          for (final c in deferred)
            _CategoryRow(
              category: c,
              color: context.scheme.outlineVariant,
              maxTokens: d.maxTokens,
              muted: true,
              showPercent: false,
            ),
        ],
        if (messages != null && messages.total > 0) ...[
          const SizedBox(height: 18),
          _MessagesBlock(
            messages: messages,
            maxTokens: d.maxTokens,
            estimated: d.estimated,
            renderedInstructions: renderedInstructions,
          ),
        ],
        if (d.sections.isNotEmpty) ...[
          const SizedBox(height: 18),
          const _SubHeading('Chi tiết theo thành phần'),
          for (final s in d.sections) _SectionTile(section: s),
        ],
        const SizedBox(height: 16),
        _Footnote(data: d),
      ],
    );
  }
}

class _HintsBlock extends StatelessWidget {
  const _HintsBlock({
    required this.hints,
    required this.activeSourceIds,
    required this.onTapSource,
  });

  final List<ContextHint> hints;
  final Set<String> activeSourceIds;
  final ValueChanged<String> onTapSource;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = context.scheme;
    final st = context.status;
    final highContrast = MediaQuery.highContrastOf(context);
    return Column(
      key: const Key('context-hints'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < hints.length; i++) ...[
          if (i > 0) const SizedBox(height: 6),
          Builder(
            builder: (context) {
              final hint = hints[i];
              final isWarn = hint.severity == 'warn';
              final accent = isWarn ? st.warning : scheme.primary;
              final bg = highContrast
                  ? scheme.surfaceContainerHigh
                  : (isWarn
                        ? accent.withValues(alpha: 0.12)
                        : scheme.surfaceContainerHigh);
              final borderColor = accent.withValues(
                alpha: highContrast ? 0.85 : (isWarn ? 0.38 : 0.25),
              );
              final canJump =
                  hint.sourceId.isNotEmpty &&
                  activeSourceIds.contains(hint.sourceId);
              return Material(
                key: Key('context-hint-$i'),
                color: bg,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: BorderSide(color: borderColor, width: 0.85),
                ),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: canJump ? () => onTapSource(hint.sourceId) : null,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: 1),
                          child: Icon(
                            isWarn
                                ? Icons.warning_amber_rounded
                                : Icons.info_outline_rounded,
                            size: 16,
                            color: accent,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                hint.title,
                                style: text.bodySmall?.copyWith(
                                  fontWeight: FontWeight.w700,
                                  color: scheme.onSurface,
                                  height: 1.25,
                                ),
                              ),
                              if (hint.detail.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text(
                                  hint.detail,
                                  style: text.labelSmall?.copyWith(
                                    color: scheme.onSurfaceVariant,
                                    height: 1.35,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        if (canJump) ...[
                          const SizedBox(width: 4),
                          Padding(
                            padding: const EdgeInsets.only(top: 1),
                            child: Icon(
                              Icons.chevron_right_rounded,
                              size: 16,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ],
      ],
    );
  }
}

class _EstimatedSourcesNotice extends StatelessWidget {
  const _EstimatedSourcesNotice();

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = context.scheme;
    return Container(
      key: const Key('context-sources-estimated-note'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: scheme.outlineVariant, width: 0.8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              Icons.info_outline_rounded,
              size: 15,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Chưa có dữ liệu phân rã theo file cho phiên này; chỉ có tổng token là số đo thật.',
              style: text.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
                height: 1.35,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SourcesBlock extends StatelessWidget {
  const _SourcesBlock({
    required this.sources,
    required this.maxTokens,
    required this.expanded,
    required this.highlightedSourceId,
    required this.keyForSource,
    required this.extraSourcesKey,
    required this.onToggleExpand,
  });

  final List<ContextSource> sources;
  final int maxTokens;
  final bool expanded;
  final String? highlightedSourceId;
  final GlobalKey Function(String id) keyForSource;
  final GlobalKey extraSourcesKey;
  final VoidCallback onToggleExpand;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = context.scheme;
    final reduceMotion = reduceMotionOf(context);
    final duration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 220);
    final topTokens = sources.first.tokens;
    final hasExtra = sources.length > _kInitialSourceCount;
    final primarySources = hasExtra
        ? sources.sublist(0, _kInitialSourceCount)
        : sources;
    final extraSources = hasExtra
        ? sources.sublist(_kInitialSourceCount)
        : const <ContextSource>[];

    final seenKeyIds = <String>{};
    Widget buildRow(ContextSource s) {
      final canAssignGlobalKey = s.id.isNotEmpty && seenKeyIds.add(s.id);
      final row = _SourceRow(
        key: s.id.isNotEmpty ? Key('context-source-${s.id}') : null,
        source: s,
        topTokens: topTokens,
        maxTokens: maxTokens,
        highlighted: s.id.isNotEmpty && highlightedSourceId == s.id,
      );
      return canAssignGlobalKey
          ? KeyedSubtree(key: keyForSource(s.id), child: row)
          : row;
    }

    final extraChild = expanded
        ? Column(
            key: extraSourcesKey,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [for (final s in extraSources) buildRow(s)],
          )
        : const SizedBox.shrink();

    return Column(
      key: const Key('context-sources-block'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _SubHeading('Nguồn chiếm nhiều token nhất'),
        for (final s in primarySources) buildRow(s),
        if (hasExtra) ...[
          if (reduceMotion)
            extraChild
          else
            AnimatedSize(
              key: const Key('context-sources-animated-size'),
              duration: duration,
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: extraChild,
            ),
          const SizedBox(height: 2),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const Key('context-sources-toggle'),
              onPressed: onToggleExpand,
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              icon: Icon(
                expanded
                    ? Icons.expand_less_rounded
                    : Icons.expand_more_rounded,
                size: 16,
              ),
              label: AnimatedSwitcher(
                duration: duration,
                child: Text(
                  expanded ? 'Thu gọn' : 'Xem tất cả (${sources.length})',
                  key: ValueKey(expanded),
                  style: text.labelSmall?.copyWith(
                    color: scheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _SourceRow extends StatefulWidget {
  const _SourceRow({
    super.key,
    required this.source,
    required this.topTokens,
    required this.maxTokens,
    required this.highlighted,
  });

  final ContextSource source;
  final int topTokens;
  final int maxTokens;
  final bool highlighted;

  @override
  State<_SourceRow> createState() => _SourceRowState();
}

class _SourceRowState extends State<_SourceRow> {
  bool _copied = false;
  bool _noteOpen = false;
  Timer? _copiedTimer;

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  void _copyPath() {
    final path = widget.source.path;
    if (path.isEmpty) return;
    unawaited(Clipboard.setData(ClipboardData(text: path)));
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(milliseconds: 1500), () {
      if (!mounted) return;
      setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.source;
    final text = Theme.of(context).textTheme;
    final scheme = context.scheme;
    final st = context.status;
    final reduceMotion = reduceMotionOf(context);
    final duration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 200);
    final barColor = _sourceGroupColor(context, s.group);
    final fraction = widget.topTokens > 0
        ? (s.tokens / widget.topTokens).clamp(0.0, 1.0)
        : 0.0;
    final title = s.label.isNotEmpty
        ? s.label
        : (s.path.isNotEmpty ? _shortenPath(s.path) : s.id);
    final tokenText = '${s.estimated ? '~' : ''}${formatContextTokens(s.tokens)}';
    final percentText = _formatSourcePercent(
      s.percent,
      s.tokens,
      widget.maxTokens,
    );
    final shortPath = _shortenPath(s.path);
    final sizeText = s.sizeLabel;
    final hasSubline = shortPath.isNotEmpty || sizeText.isNotEmpty;
    final hasMeta = s.group.isNotEmpty || s.note.isNotEmpty;

    return AnimatedContainer(
      duration: duration,
      curve: Curves.easeOutCubic,
      margin: const EdgeInsets.only(bottom: 4),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      decoration: BoxDecoration(
        color: widget.highlighted
            ? scheme.primaryContainer.withValues(alpha: 0.35)
            : scheme.surface.withValues(alpha: 0),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: widget.highlighted
              ? scheme.primary.withValues(alpha: 0.55)
              : scheme.surface.withValues(alpha: 0),
          width: 0.9,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: text.bodySmall?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: scheme.onSurface,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                tokenText,
                style: text.bodySmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: scheme.onSurface,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              if (percentText.isNotEmpty) ...[
                const SizedBox(width: 6),
                Text(
                  percentText,
                  style: text.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ],
          ),
          if (hasSubline) ...[
            const SizedBox(height: 2),
            Row(
              children: [
                if (shortPath.isNotEmpty)
                  Flexible(
                    child: Tooltip(
                      message: s.path,
                      child: Text(
                        shortPath,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: text.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                          fontSize: 11,
                        ),
                      ),
                    ),
                  ),
                if (shortPath.isNotEmpty && sizeText.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Text(
                      '·',
                      style: text.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                        fontSize: 11,
                      ),
                    ),
                  ),
                if (sizeText.isNotEmpty)
                  Text(
                    sizeText,
                    style: text.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontSize: 11,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                if (s.path.isNotEmpty) ...[
                  const SizedBox(width: 4),
                  Tooltip(
                    message: _copied ? 'Đã sao chép' : 'Sao chép đường dẫn',
                    child: InkWell(
                      key: Key('context-source-copy-${s.id}'),
                      borderRadius: BorderRadius.circular(5),
                      onTap: _copyPath,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 3,
                          vertical: 2,
                        ),
                        child: AnimatedSwitcher(
                          duration: duration,
                          child: _copied
                              ? Row(
                                  key: const ValueKey('copied'),
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Icons.check_rounded,
                                      size: 12,
                                      color: st.success,
                                    ),
                                    const SizedBox(width: 2),
                                    Text(
                                      'Đã sao chép',
                                      style: text.labelSmall?.copyWith(
                                        color: st.success,
                                        fontSize: 10,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ],
                                )
                              : Icon(
                                  Icons.content_copy_rounded,
                                  key: const ValueKey('copy'),
                                  size: 13,
                                  color: scheme.onSurfaceVariant,
                                ),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ],
          if (hasMeta) ...[
            const SizedBox(height: 4),
            Row(
              children: [
                if (s.group.isNotEmpty) Flexible(child: _GroupChip(group: s.group)),
                if (s.note.isNotEmpty) ...[
                  if (s.group.isNotEmpty) const SizedBox(width: 6),
                  Tooltip(
                    message: s.note,
                    child: InkWell(
                      key: Key('context-source-note-${s.id}'),
                      borderRadius: BorderRadius.circular(5),
                      onTap: () => setState(() => _noteOpen = !_noteOpen),
                      child: Padding(
                        padding: const EdgeInsets.all(2),
                        child: Icon(
                          Icons.info_outline_rounded,
                          size: 14,
                          color: _noteOpen
                              ? scheme.primary
                              : scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ],
          if (s.note.isNotEmpty)
            if (reduceMotion)
              (_noteOpen
                  ? Padding(
                      padding: const EdgeInsets.only(top: 5),
                      child: Container(
                        key: Key('context-source-note-body-${s.id}'),
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHigh,
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(
                            color: scheme.outlineVariant,
                            width: 0.75,
                          ),
                        ),
                        child: Text(
                          s.note,
                          style: text.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                            height: 1.35,
                          ),
                        ),
                      ),
                    )
                  : const SizedBox.shrink())
            else
              AnimatedSize(
                duration: duration,
                curve: Curves.easeOutCubic,
                alignment: Alignment.topCenter,
                child: _noteOpen
                    ? Padding(
                        padding: const EdgeInsets.only(top: 5),
                        child: Container(
                          key: Key('context-source-note-body-${s.id}'),
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: scheme.surfaceContainerHigh,
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: scheme.outlineVariant,
                              width: 0.75,
                            ),
                          ),
                          child: Text(
                            s.note,
                            style: text.labelSmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                              height: 1.35,
                            ),
                          ),
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
          const SizedBox(height: 5),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: SizedBox(
              height: 3,
              child: LinearProgressIndicator(
                value: fraction,
                backgroundColor: scheme.surfaceContainerHighest,
                color: barColor.withValues(alpha: 0.85),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _GroupChip extends StatelessWidget {
  const _GroupChip({required this.group});

  final String group;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final color = _sourceGroupColor(context, group);
    final isUnknown = color == scheme.outline;
    final fg = isUnknown ? scheme.onSurfaceVariant : color;
    final highContrast = MediaQuery.highContrastOf(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        color: highContrast
            ? scheme.surfaceContainerHigh
            : color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(5),
        border: Border.all(
          color: color.withValues(alpha: highContrast ? 0.85 : 0.30),
          width: 0.75,
        ),
      ),
      child: Text(
        groupLabel(group),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: fg,
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          height: 1.2,
        ),
      ),
    );
  }
}

class _SubHeading extends StatelessWidget {
  const _SubHeading(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Text(
        text,
        style: Theme.of(context).textTheme.labelMedium?.copyWith(
          color: context.scheme.onSurfaceVariant,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

class _Summary extends StatelessWidget {
  const _Summary({required this.data});

  final ContextUsage data;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = context.scheme;
    final limit = data.maxTokens > 0
        ? ' / ${formatContextTokens(data.maxTokens)}'
        : '';
    final pct = data.maxTokens > 0
        ? ' · ${data.percentage.toStringAsFixed(1).replaceAll('.', ',')}%'
        : '';
    final danger = data.percentage >= 90;
    final warn = data.percentage >= 70;
    final color = danger
        ? scheme.error
        : (warn ? context.status.warning : scheme.onSurface);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${formatContextTokens(data.totalTokens)}$limit token$pct',
          key: const Key('context-usage-total'),
          style: text.titleMedium?.copyWith(
            fontWeight: FontWeight.w800,
            color: color,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          [
            if (data.model.isNotEmpty) data.model,
            if (data.estimated) 'ước tính thành phần',
          ].join(' · '),
          style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
      ],
    );
  }
}

class _StackedBar extends StatelessWidget {
  const _StackedBar({required this.categories, required this.maxTokens});

  final List<ContextCategory> categories;
  final int maxTokens;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final sum = categories.fold<int>(0, (a, c) => a + c.tokens);
    final denom = maxTokens > sum ? maxTokens : sum;
    final all = categories.where((c) => c.tokens > 0).toList();
    return Semantics(
      label: 'Thanh phân rã cửa sổ ngữ cảnh',
      child: ClipRRect(
        key: const Key('context-usage-bar'),
        borderRadius: BorderRadius.circular(6),
        child: Container(
          height: 14,
          color: scheme.surfaceContainerHighest,
          child: denom <= 0
              ? null
              : Row(
                  children: [
                    for (var i = 0; i < all.length; i++)
                      if (!all[i].isFree)
                        Expanded(
                          flex: all[i].tokens,
                          child: Container(
                            color: contextCategoryColor(context, all[i], i),
                          ),
                        ),
                    // Phần còn trống lấy nền của thanh
                    Expanded(
                      flex:
                          (denom -
                                  all
                                      .where((c) => !c.isFree)
                                      .fold<int>(0, (a, c) => a + c.tokens))
                              .clamp(0, denom),
                      child: const SizedBox.shrink(),
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}

class _CategoryRow extends StatelessWidget {
  const _CategoryRow({
    required this.category,
    required this.color,
    required this.maxTokens,
    this.muted = false,
    this.showPercent = true,
  });

  final ContextCategory category;
  final Color color;
  final int maxTokens;
  final bool muted;
  final bool showPercent;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = context.scheme;
    final fg = muted ? scheme.onSurfaceVariant : scheme.onSurface;
    return Padding(
      key: Key('context-category-${category.id}'),
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Container(
            width: 10,
            height: 10,
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(3),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              category.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: text.bodySmall?.copyWith(color: fg),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            formatContextTokens(category.tokens),
            style: text.bodySmall?.copyWith(
              color: fg,
              fontWeight: FontWeight.w700,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          if (showPercent)
            SizedBox(
              width: 52,
              child: Text(
                _percent(category.tokens, maxTokens),
                textAlign: TextAlign.right,
                style: text.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _MessagesBlock extends StatelessWidget {
  const _MessagesBlock({
    required this.messages,
    required this.maxTokens,
    required this.estimated,
    this.renderedInstructions,
  });

  final ContextMessages messages;
  final int maxTokens;
  final bool estimated;
  final ContextSource? renderedInstructions;

  @override
  Widget build(BuildContext context) {
    final m = messages;
    final hasRendered = !estimated && renderedInstructions != null;
    final renderedNote = hasRendered
        ? (renderedInstructions!.note.isNotEmpty
              ? renderedInstructions!.note
              : 'CLI chèn lại nội dung file hướng dẫn project vào tin nhắn nên phần này trùng nội dung.')
        : null;
    final otherLabel = estimated
        ? 'Hệ thống, tool và lịch sử cũ hơn'
        : (hasRendered
              ? 'Bản render hướng dẫn project (trùng nội dung)'
              : 'Chưa phân loại');
    final rows = <(String, int, String?)>[
      ('Tin nhắn người dùng', m.userTokens, null),
      ('Phản hồi của model', m.assistantTokens, null),
      ('Suy nghĩ', m.thinkingTokens, null),
      ('Lệnh gọi tool', m.toolCallTokens, null),
      ('Kết quả tool', m.toolResultTokens, null),
      ('Tệp đính kèm & nhắc nhở hệ thống', m.attachmentTokens, null),
      (otherLabel, m.otherTokens, renderedNote),
    ].where((r) => r.$2 > 0).toList();
    final total = m.total;
    final tools = m.tools.where((t) => t.total > 0).take(8).toList();
    return Column(
      key: const Key('context-messages-block'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _SubHeading(
          estimated
              ? 'Tin nhắn (ước tính) · ${formatContextTokens(total)}'
              : 'Tin nhắn · ${formatContextTokens(total)}',
        ),
        for (final r in rows)
          _ShareRow(
            label: r.$1,
            tokens: r.$2,
            total: total,
            infoTooltip: r.$3,
          ),
        if (tools.isNotEmpty) ...[
          const SizedBox(height: 12),
          const _SubHeading('Theo tool (lệnh + kết quả)'),
          for (final t in tools)
            _ShareRow(
              label: t.name,
              tokens: t.total,
              total: tools.first.total,
              trailingNote:
                  '${formatContextTokens(t.callTokens)} + ${formatContextTokens(t.resultTokens)}',
            ),
        ],
      ],
    );
  }
}

/// Một dòng có thanh tỉ lệ nhỏ phía dưới
class _ShareRow extends StatelessWidget {
  const _ShareRow({
    required this.label,
    required this.tokens,
    required this.total,
    this.trailingNote,
    this.infoTooltip,
  });

  final String label;
  final int tokens;
  final int total;
  final String? trailingNote;
  final String? infoTooltip;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = context.scheme;
    final fraction = total > 0 ? (tokens / total).clamp(0.0, 1.0) : 0.0;
    final labelText = Text(
      label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: text.bodySmall,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: infoTooltip == null
                    ? labelText
                    : Tooltip(
                        message: infoTooltip!,
                        child: Row(
                          children: [
                            Flexible(child: labelText),
                            const SizedBox(width: 4),
                            Icon(
                              Icons.info_outline_rounded,
                              size: 13,
                              color: scheme.onSurfaceVariant,
                            ),
                          ],
                        ),
                      ),
              ),
              if (trailingNote != null) ...[
                Text(
                  trailingNote!,
                  style: text.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 8),
              ],
              Text(
                formatContextTokens(tokens),
                style: text.bodySmall?.copyWith(fontWeight: FontWeight.w700),
              ),
            ],
          ),
          const SizedBox(height: 3),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: SizedBox(
              height: 3,
              child: LinearProgressIndicator(
                value: fraction,
                backgroundColor: scheme.surfaceContainerHighest,
                color: scheme.primary.withAlpha(190),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionTile extends StatelessWidget {
  const _SectionTile({required this.section});

  final ContextSection section;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = context.scheme;
    final items = [...section.items]
      ..sort((a, b) => b.tokens.compareTo(a.tokens));
    return Theme(
      data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
      child: ExpansionTile(
        key: Key('context-section-${section.id}'),
        tilePadding: EdgeInsets.zero,
        childrenPadding: const EdgeInsets.only(left: 4, bottom: 6),
        dense: true,
        title: Text(
          section.title,
          style: text.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
        ),
        subtitle: Text(
          '${items.length} mục',
          style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              formatContextTokens(section.totalTokens),
              style: text.bodySmall?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(width: 4),
            Icon(
              Icons.expand_more_rounded,
              size: 18,
              color: scheme.onSurfaceVariant,
            ),
          ],
        ),
        children: [for (final i in items) _ItemRow(item: i)],
      ),
    );
  }
}

class _ItemRow extends StatelessWidget {
  const _ItemRow({required this.item});

  final ContextItem item;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = context.scheme;
    final muted = item.deferred;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  item.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: text.bodySmall?.copyWith(
                    color: muted ? scheme.onSurfaceVariant : scheme.onSurface,
                  ),
                ),
                if (item.detail.isNotEmpty || muted)
                  Text(
                    [
                      if (item.detail.isNotEmpty) item.detail,
                      if (muted) 'chưa nạp',
                    ].join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: text.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontSize: 10.5,
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Text(
            formatContextTokens(item.tokens),
            style: text.bodySmall?.copyWith(
              color: muted ? scheme.onSurfaceVariant : scheme.onSurface,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

class _Footnote extends StatelessWidget {
  const _Footnote({required this.data});

  final ContextUsage data;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = context.scheme;
    final lines = <String>[
      if (data.autoCompactThreshold != null)
        'Tự nén ngữ cảnh khi đạt ${formatContextTokens(data.autoCompactThreshold!)} token.',
      if (data.sourceNote.isNotEmpty) data.sourceNote,
    ];
    if (lines.isEmpty) return const SizedBox.shrink();
    return Text(
      lines.join('\n'),
      key: const Key('context-usage-footnote'),
      style: text.labelSmall?.copyWith(
        color: scheme.onSurfaceVariant,
        height: 1.4,
      ),
    );
  }
}
