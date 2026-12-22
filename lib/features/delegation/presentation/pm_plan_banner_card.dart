import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/liquid_glass.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_map_screen.dart';

/// Thẻ ghim tại chỗ (KHÔNG dùng hộp thoại tự bật) hiển thị kế hoạch phân rã PM của conversation.
/// Tự cập nhật realtime qua Socket.IO `pm:plan:update` và đối soát `GET` sau mỗi thao tác.
class PmPlanBannerCard extends StatefulWidget {
  const PmPlanBannerCard({
    super.key,
    required this.serverAddress,
    required this.conversationId,
    this.repository = const DelegationRepository(),
    this.planStream,
    this.onChanged,
  });

  final String serverAddress;
  final String conversationId;
  final DelegationRepository repository;
  final Stream<dynamic>? planStream;

  /// Gọi khi có sự kiện kế hoạch của conversation này (để canvas tải lại chip Sơ đồ phân rã)
  final VoidCallback? onChanged;

  @override
  State<PmPlanBannerCard> createState() => _PmPlanBannerCardState();
}

class _PmPlanBannerCardState extends State<PmPlanBannerCard> {
  PmPlan? _plan;
  bool _busy = false;
  String _busyLabel = '';
  String _error = '';
  StreamSubscription<dynamic>? _sub;

  @override
  void initState() {
    super.initState();
    _subscribe();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant PmPlanBannerCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverAddress != widget.serverAddress ||
        oldWidget.conversationId != widget.conversationId) {
      setState(() {
        _plan = null;
        _error = '';
      });
      unawaited(_load());
    }
  }

  void _subscribe() {
    final stream =
        widget.planStream ?? AppDependencies.socket.on('pm:plan:update');
    _sub = stream.listen((data) {
      if (!mounted || data is! Map) return;
      final rootId = '${data['rootConversationId'] ?? ''}';
      final rawPlan = data['plan'];
      if (rawPlan is! Map) return;
      final parsed = PmPlan.fromJson(Map<String, dynamic>.from(rawPlan));
      if (rootId == widget.conversationId ||
          parsed.parentConversationId == widget.conversationId ||
          parsed.rootConversationId == widget.conversationId) {
        setState(() {
          _plan = parsed;
          _error = '';
        });
        widget.onChanged?.call();
      }
    });
  }

  Future<void> _load() async {
    if (widget.conversationId.trim().isEmpty) return;
    final fresh = await widget.repository.fetchLatestPlan(
      widget.serverAddress,
      parentConversationId: widget.conversationId,
    );
    if (!mounted) return;
    setState(() => _plan = fresh);
  }

  Future<void> _approve() async {
    final plan = _plan;
    if (_busy || plan == null) return;
    setState(() {
      _busy = true;
      _busyLabel = 'Đang duyệt…';
      _error = '';
    });
    final res = await widget.repository.approvePlan(
      widget.serverAddress,
      planId: plan.planId,
    );
    if (!mounted) return;
    final fresh = await widget.repository.fetchLatestPlan(
      widget.serverAddress,
      planId: plan.planId,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _busyLabel = '';
      if (fresh != null) {
        _plan = fresh;
      } else if (res.plan != null) {
        _plan = res.plan;
      }
      if (res.error != null) _error = res.error!;
    });
  }

  Future<void> _reject() async {
    final plan = _plan;
    if (_busy || plan == null) return;
    setState(() {
      _busy = true;
      _busyLabel = 'Đang từ chối…';
      _error = '';
    });
    final res = await widget.repository.rejectPlan(
      widget.serverAddress,
      planId: plan.planId,
    );
    if (!mounted) return;
    final fresh = await widget.repository.fetchLatestPlan(
      widget.serverAddress,
      planId: plan.planId,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _busyLabel = '';
      if (fresh != null) {
        _plan = fresh;
      } else if (res.plan != null) {
        _plan = res.plan;
      }
      if (res.error != null) _error = res.error!;
    });
  }

  void _openMap() {
    final plan = _plan;
    if (plan == null) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PmPlanMapScreen(
          serverAddress: widget.serverAddress,
          initialPlan: plan,
          repository: widget.repository,
          planStream: widget.planStream,
        ),
      ),
    );
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final dur = reduceMotion ? Duration.zero : const Duration(milliseconds: 220);
    final plan = _plan;
    // Chỉ hiện khi kế hoạch còn đang chạy (chờ duyệt, đã duyệt, đang thực thi). Xong thì chip ở lượt
    // đã lập kế hoạch thay thế (xem canvas/pm_plans.dart).
    final show = plan != null && (plan.isPendingApproval || plan.isExecuting);

    return AnimatedSize(
      duration: dur,
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: AnimatedSwitcher(
        duration: dur,
        child: !show
            ? const SizedBox.shrink(key: ValueKey('pm-plan-empty'))
            : Padding(
                key: ValueKey('pm-plan-${plan.planId}'),
                padding: const EdgeInsets.only(bottom: 6),
                child: _buildCard(context, plan),
              ),
      ),
    );
  }

  Widget _buildCard(BuildContext context, PmPlan plan) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final accent = switch (plan.status) {
      'completed' => context.status.success,
      'executing' || 'approved' => scheme.primary,
      'failed' => scheme.error,
      _ => context.status.warning,
    };

    return LiquidGlassPill(
      cornerRadius: 16,
      shadowBlur: 8,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(Icons.account_tree_rounded, size: 17, color: accent),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Kế hoạch PM · ${plan.tasks.length} việc con (${plan.statusLabel})',
                    style: textTheme.labelLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: scheme.onSurface,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                TextButton.icon(
                  key: const Key('pm-plan-open-map'),
                  onPressed: _openMap,
                  icon: const Icon(Icons.hub_outlined, size: 16),
                  label: const Text('Xem sơ đồ'),
                ),
              ],
            ),
            Text(
              plan.goal,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (final t in plan.tasks.take(4))
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      '${t.id}: ${t.shortModelName}',
                      style: textTheme.labelSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                if (plan.tasks.length > 4)
                  Text(
                    '+${plan.tasks.length - 4}',
                    style: textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
              ],
            ),
            if (_error.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                _error,
                style: textTheme.bodySmall?.copyWith(color: scheme.error),
              ),
            ],
            if (plan.isPendingApproval) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  if (_busy) ...[
                    const SizedBox(
                      width: 14,
                      height: 14,
                      child: ThrottledSpinner(strokeWidth: 2),
                    ),
                    const SizedBox(width: 8),
                    Text(_busyLabel, style: textTheme.bodySmall),
                  ] else ...[
                    FilledButton.icon(
                      key: const Key('pm-plan-approve-btn'),
                      onPressed: _approve,
                      icon: const Icon(Icons.play_arrow_rounded, size: 17),
                      label: const Text('Duyệt & Chạy'),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton(
                      key: const Key('pm-plan-reject-btn'),
                      onPressed: _reject,
                      child: const Text('Từ chối'),
                    ),
                  ],
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
