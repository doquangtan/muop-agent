import 'dart:async';

import 'package:muop_agent/core/theme/ai_brand.dart';
import 'package:muop_agent/core/widgets/ai_brand_icon.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/agy_auth/presentation/agy_verification_banner.dart';
import 'package:muop_agent/features/chat/presentation/quota_detail_sheet.dart';
import 'package:muop_agent/features/quota/data/quota_overview_repository.dart';
import 'package:muop_agent/features/quota/domain/quota_overview_entities.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Nội dung xem nhanh "Quota các CLI" (5h & tuần) cho mọi tài khoản Main và Sandbox.
/// Dùng chung cho cột bên phải trên desktop ([QuotaOverviewPanel]) và màn hình riêng trên mobile
/// ([QuotaOverviewScreen]).
///
/// Trạng thái dữ liệu chỉ đổi khi máy chủ xác nhận (không cập nhật lạc quan). Bấm Làm mới giữ nguyên
/// dữ liệu đang có trên màn hình, chỉ hiện `Đang làm mới…` và khóa nút chống bấm đúp.
class QuotaOverviewView extends StatefulWidget {
  const QuotaOverviewView({
    super.key,
    required this.serverAddress,
    this.repository = const HttpQuotaOverviewRepository(),
    this.refreshKey,
    this.onClose,
    this.showHeading = true,
  });

  final String serverAddress;
  final QuotaOverviewRepository repository;

  /// Đổi giá trị (khác null) thì cập nhật âm thầm (`refresh: false`) khi socket báo quota đổi.
  final Object? refreshKey;

  final VoidCallback? onClose;

  /// `false` khi nằm trong AppBar của màn hình riêng (đã có tiêu đề).
  final bool showHeading;

  @override
  State<QuotaOverviewView> createState() => _QuotaOverviewViewState();
}

class _QuotaOverviewViewState extends State<QuotaOverviewView> {
  CliQuotaOverview? _data;
  bool _loading = false;

  /// Tăng mỗi lần bắt đầu tải để bỏ qua kết quả của lần tải cũ.
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant QuotaOverviewView old) {
    super.didUpdateWidget(old);
    if (old.serverAddress != widget.serverAddress) {
      _data = null;
      unawaited(_load());
    } else if (widget.refreshKey != null &&
        old.refreshKey != widget.refreshKey) {
      if (!_loading) {
        unawaited(_load(refresh: false, silent: true));
      }
    }
  }

  Future<void> _load({bool refresh = false, bool silent = false}) async {
    if (!silent && _loading && _data != null) return;
    final gen = ++_generation;
    if (!silent) {
      setState(() => _loading = true);
    }
    final result = await widget.repository.fetch(
      address: widget.serverAddress,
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
    final d = _data;
    if (d == null) return 'loading';
    if (!d.ok) return 'error';
    if (d.items.isEmpty) return 'empty';
    return 'data';
  }

  Widget _buildBody(BuildContext context) {
    final d = _data;
    if (d == null) {
      return const _Message(
        key: Key('quota-overview-loading'),
        spinner: true,
        text: 'Đang tải quota các CLI…',
      );
    }
    if (!d.ok) {
      return _Message(
        key: const Key('quota-overview-error'),
        icon: Icons.error_outline_rounded,
        text: d.error.isEmpty ? 'Không lấy được dữ liệu quota' : d.error,
        actionLabel: _loading ? 'Đang thử lại…' : 'Thử lại',
        onAction: _loading ? null : () => unawaited(_load(refresh: true)),
      );
    }
    if (d.items.isEmpty) {
      return const _Message(
        key: Key('quota-overview-empty'),
        icon: Icons.speed_rounded,
        text: 'Chưa có tài khoản CLI nào để hiển thị quota.',
      );
    }
    return ListView.separated(
      key: const Key('quota-overview-list'),
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 24),
      itemCount: d.items.length,
      separatorBuilder: (context, index) => const SizedBox(height: 10),
      itemBuilder: (context, index) => _CliQuotaCard(item: d.items[index]),
    );
  }
}

class _Toolbar extends StatelessWidget {
  const _Toolbar({
    required this.showHeading,
    required this.busy,
    required this.onRefresh,
    required this.onClose,
  });

  final bool showHeading;
  final bool busy;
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
                    'Quota các CLI',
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
                key: const Key('quota-overview-refreshing'),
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
              key: const Key('quota-overview-refresh'),
              tooltip: 'Làm mới',
              visualDensity: VisualDensity.compact,
              onPressed: onRefresh,
              icon: const Icon(Icons.refresh_rounded, size: 19),
            ),
          if (onClose != null)
            IconButton(
              key: const Key('quota-overview-close'),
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
                key: const Key('quota-overview-retry'),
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

class _CliQuotaCard extends StatelessWidget {
  const _CliQuotaCard({required this.item});

  final CliQuotaOverviewItem item;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final text = Theme.of(context).textTheme;
    final highContrast = MediaQuery.highContrastOf(context);
    final borderColor = highContrast ? scheme.outline : scheme.outlineVariant;
    final badgeLabel = !item.enabled
        ? 'Đang tắt'
        : (!item.loggedIn && !item.hasData ? 'Chưa đăng nhập' : null);

    return Container(
      key: Key('quota-item-${item.id}'),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainer,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: borderColor, width: highContrast ? 1.2 : 0.8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Row(
                  children: [
                    if (AiBrand.ofProviderKey(item.provider)
                        case final brand?) ...[
                      AiBrandIcon(brand: brand, size: 17),
                      const SizedBox(width: 8),
                    ],
                    Expanded(
                      child: Text(
                        item.headerLine,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: text.labelLarge?.copyWith(
                          fontWeight: FontWeight.w700,
                          color:
                              AiBrand.ofProviderKey(item.provider)?.color ??
                              scheme.onSurface,
                          height: 1.25,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (badgeLabel != null) ...[
                const SizedBox(width: 8),
                _StatusBadge(
                  label: badgeLabel,
                  color: !item.enabled
                      ? scheme.onSurfaceVariant
                      : context.status.warning,
                ),
              ] else if (item.plan.trim().isNotEmpty) ...[
                const SizedBox(width: 8),
                _StatusBadge(
                  label: item.plan.trim(),
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),
          if (item.hasData)
            _GroupsBody(groups: item.groups)
          else if (item.needsVerification)
            AgyVerificationBanner(
              url: item.verificationUrl,
              message: item.error,
              compact: true,
            )
          else
            Text(
              item.error.isNotEmpty
                  ? item.error
                  : (!item.loggedIn
                        ? 'Chưa đăng nhập'
                        : 'Chưa có dữ liệu quota'),
              style: text.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
                height: 1.35,
              ),
            ),
        ],
      ),
    );
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final highContrast = MediaQuery.highContrastOf(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: highContrast
            ? scheme.surfaceContainerHighest
            : color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: highContrast ? color : color.withValues(alpha: 0.35),
          width: 0.75,
        ),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}

class _GroupsBody extends StatelessWidget {
  const _GroupsBody({required this.groups});

  final List<ModelQuotaGroup> groups;

  @override
  Widget build(BuildContext context) {
    final nonEmpty = groups.where((g) => g.buckets.isNotEmpty).toList();
    if (nonEmpty.length == 1) {
      return _GroupBuckets(group: nonEmpty.first);
    }
    final text = Theme.of(context).textTheme;
    final scheme = context.scheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < nonEmpty.length; i++) ...[
          if (i > 0) ...[
            const SizedBox(height: 8),
            Divider(height: 1, thickness: 0.6, color: scheme.outlineVariant),
            const SizedBox(height: 8),
          ],
          if (nonEmpty[i].displayName.trim().isNotEmpty) ...[
            Text(
              nonEmpty[i].displayName.trim(),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: text.labelMedium?.copyWith(
                fontWeight: FontWeight.w700,
                color: scheme.primary,
              ),
            ),
            const SizedBox(height: 6),
          ],
          _GroupBuckets(group: nonEmpty[i]),
        ],
      ],
    );
  }
}

class _GroupBuckets extends StatelessWidget {
  const _GroupBuckets({required this.group});

  final ModelQuotaGroup group;

  @override
  Widget build(BuildContext context) {
    final fiveHour = CliQuotaOverviewItem.findFiveHourBucket(group);
    final weekly = CliQuotaOverviewItem.findWeeklyBucket(group);
    final others = CliQuotaOverviewItem.otherBuckets(group);

    final rows = <Widget>[
      if (fiveHour != null) _BucketRow(label: '5h', bucket: fiveHour),
      if (weekly != null) _BucketRow(label: 'Tuần', bucket: weekly),
      for (final b in others)
        _BucketRow(
          label: b.displayName.trim().isNotEmpty
              ? b.displayName.trim()
              : (b.window.trim().isNotEmpty ? b.window.trim() : b.bucketId),
          bucket: b,
        ),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < rows.length; i++) ...[
          if (i > 0) const SizedBox(height: 8),
          rows[i],
        ],
      ],
    );
  }
}

class _BucketRow extends StatelessWidget {
  const _BucketRow({required this.label, required this.bucket});

  final String label;
  final ModelQuotaBucket bucket;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final text = Theme.of(context).textTheme;
    final color = quotaStatusColor(context, bucket.remainingPercent);
    final pct = bucket.remainingPercent.round().clamp(0, 100);
    final resetCompact = formatQuotaResetCompact(bucket.resetTime);
    final resetFull = formatQuotaReset(bucket.resetTime);

    final row = Row(
      children: [
        SizedBox(
          width: 40,
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: text.labelSmall?.copyWith(
              fontWeight: FontWeight.w700,
              color: scheme.onSurface,
            ),
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              minHeight: 5,
              value: bucket.remainingFraction.clamp(0.0, 1.0),
              backgroundColor: scheme.surfaceContainerHighest,
              valueColor: AlwaysStoppedAnimation<Color>(color),
            ),
          ),
        ),
        const SizedBox(width: 8),
        SizedBox(
          width: 34,
          child: Text(
            '$pct%',
            textAlign: TextAlign.right,
            style: text.labelSmall?.copyWith(
              fontFamily: 'monospace',
              fontWeight: FontWeight.w800,
              color: color,
            ),
          ),
        ),
        if (resetCompact != null) ...[
          const SizedBox(width: 6),
          Text(
            resetCompact,
            maxLines: 1,
            style: text.labelSmall?.copyWith(
              fontSize: 10.5,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );

    if (resetFull == null) return row;
    return Tooltip(message: resetFull, child: row);
  }
}
