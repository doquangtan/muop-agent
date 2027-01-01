import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/ai_brand.dart';
import 'package:muop_agent/core/widgets/ai_brand_icon.dart';
import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/liquid_glass.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/coordinator_switch_sheet.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_map_screen.dart';
import 'package:muop_agent/features/subagents/data/subagent_repository.dart';
import 'package:muop_agent/features/subagents/domain/subagent_detail_models.dart';
import 'package:muop_agent/features/subagents/presentation/subagent_detail_sheet.dart';

// Re-export để chat_canvas_view (và part canvas/pm_plans.dart) dùng trực tiếp PmEventRow.
export 'package:muop_agent/features/delegation/presentation/pm_event_row.dart';

/// Thẻ ghim tại chỗ (KHÔNG dùng hộp thoại tự bật) hiển thị kế hoạch phân rã PM của conversation.
/// Tự cập nhật realtime qua Socket.IO `pm:plan:update` / `pm:event` và đối soát `GET` sau mỗi thao tác.
class PmPlanBannerCard extends StatefulWidget {
  const PmPlanBannerCard({
    super.key,
    required this.serverAddress,
    required this.conversationId,
    this.initialPlan,
    this.repository = const DelegationRepository(),
    this.planStream,
    this.eventStream,
    this.connectEvents,
    this.onChanged,
    this.onCancelPlan,
    this.cancelling = false,
    this.currentModel = '',
    this.initialCoordinatorStream,
    this.onCoordinatorSwitched,
  });

  final String serverAddress;
  final String conversationId;

  /// Kế hoạch đã được parent tải sẵn (nếu có) để tránh gọi lại `GET /api/delegation/plan/latest`
  /// mỗi lần banner mount lại (ví dụ khi cuộn ngược lại trong ListView sau khi tải thêm trang cũ).
  /// Banner vẫn đối soát khi reconnect, khi có sự kiện `pm:event`, và sau khi duyệt/từ chối.
  final PmPlan? initialPlan;
  final DelegationRepository repository;
  final Stream<dynamic>? planStream;
  final Stream<dynamic>? eventStream;
  final Stream<void>? connectEvents;

  /// Gọi khi có sự kiện kế hoạch của conversation này (để canvas tải lại chip Sơ đồ phân rã)
  final VoidCallback? onChanged;

  /// Canvas xác nhận hủy và đối soát lại cả kế hoạch lẫn trạng thái PM.
  final Future<void> Function(String planId)? onCancelPlan;
  final bool cancelling;

  /// Model điều phối hiện tại của conversation (hiển thị và chọn sẵn trong bảng đổi điều phối).
  final String currentModel;

  /// Trạng thái stream hiện tại của điều phối viên (nếu đang chạy lúc mở sơ đồ).
  final ChatTurnStreamState? initialCoordinatorStream;

  /// Gọi sau khi máy chủ xác nhận đổi điều phối viên và đã đối soát `GET plan` + `pm-mode`.
  final CoordinatorSwitchedCallback? onCoordinatorSwitched;

  @override
  State<PmPlanBannerCard> createState() => _PmPlanBannerCardState();
}

class _PmPlanBannerCardState extends State<PmPlanBannerCard> {
  PmPlan? _plan;
  String _latestEventHint = '';
  bool _busy = false;
  String _busyLabel = '';
  String _error = '';
  StreamSubscription<dynamic>? _sub;
  StreamSubscription<PmEvent>? _eventSub;
  StreamSubscription<void>? _reconnectSub;

  bool _samePlanSnapshot(PmPlan? a, PmPlan? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return false;
    return a.planId == b.planId &&
        a.status == b.status &&
        a.updatedAt == b.updatedAt &&
        a.verifyRound == b.verifyRound &&
        a.completedCount == b.completedCount &&
        a.runningCount == b.runningCount &&
        a.tasks.length == b.tasks.length;
  }

  @override
  void initState() {
    super.initState();
    _plan = widget.initialPlan;
    _subscribe();
    if (widget.initialPlan == null) {
      unawaited(_load());
    }
  }

  @override
  void didUpdateWidget(covariant PmPlanBannerCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverAddress != widget.serverAddress ||
        oldWidget.conversationId != widget.conversationId) {
      _sub?.cancel();
      _eventSub?.cancel();
      _reconnectSub?.cancel();
      setState(() {
        _plan = widget.initialPlan;
        _latestEventHint = '';
        _error = '';
      });
      _subscribe();
      if (widget.initialPlan == null) {
        unawaited(_load());
      }
      return;
    }
    if (oldWidget.planStream != widget.planStream ||
        oldWidget.eventStream != widget.eventStream ||
        oldWidget.connectEvents != widget.connectEvents) {
      _sub?.cancel();
      _eventSub?.cancel();
      _reconnectSub?.cancel();
      _subscribe();
    }
    if (widget.initialPlan != null &&
        !_samePlanSnapshot(oldWidget.initialPlan, widget.initialPlan)) {
      setState(() {
        _plan = widget.initialPlan;
        if (!widget.initialPlan!.isActive) _latestEventHint = '';
      });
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
          if (!parsed.isActive) _latestEventHint = '';
        });
        widget.onChanged?.call();
      }
    });
    _eventSub = widget.repository
        .watchPmEvents(
          parentConversationId: widget.conversationId,
          rawStream: widget.eventStream,
        )
        .listen((event) {
          if (!mounted) return;
          final plan = _plan;
          if (plan != null &&
              event.planId.isNotEmpty &&
              event.planId != plan.planId) {
            return;
          }
          setState(() {
            _latestEventHint = event.displayLabel;
          });
          if (event.kind == 'plan_approved' ||
              event.kind == 'plan_rejected' ||
              event.kind == 'plan_closed' ||
              event.kind == 'verify_requested' ||
              event.kind == 'decision_required' ||
              event.kind == 'coordinator_changed') {
            unawaited(_load());
            widget.onChanged?.call();
          }
        });
    _reconnectSub = widget.repository
        .watchReconnect(connectEvents: widget.connectEvents)
        .listen((_) {
          if (!mounted) return;
          unawaited(_load());
        });
  }

  Future<void> _load() async {
    if (widget.conversationId.trim().isEmpty) return;
    final fresh = await widget.repository.fetchLatestPlan(
      widget.serverAddress,
      parentConversationId: widget.conversationId,
    );
    if (!mounted) return;
    setState(() {
      _plan = fresh;
      if (fresh == null || !fresh.isActive) _latestEventHint = '';
    });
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
    if (fresh != null || res.plan != null) {
      widget.onChanged?.call();
    }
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
    if (fresh != null || res.plan != null) {
      widget.onChanged?.call();
    }
  }

  void _onNotePlan(PmPlan plan) {
    if (!mounted) return;
    setState(() {
      _plan = plan;
      _error = '';
    });
    widget.onChanged?.call();
  }

  Future<void> _requestRevision() async {
    final plan = _plan;
    if (_busy || plan == null || plan.revisionRequested) return;
    setState(() {
      _busy = true;
      _busyLabel = 'Đang gửi…';
      _error = '';
    });
    final res = await widget.repository.requestRevision(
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
    if (fresh != null || res.plan != null) {
      widget.onChanged?.call();
    }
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
          eventStream: widget.eventStream,
          connectEvents: widget.connectEvents,
          currentModel: widget.currentModel,
          initialCoordinatorStream: widget.initialCoordinatorStream,
          onCoordinatorSwitched: widget.onCoordinatorSwitched,
        ),
      ),
    );
  }

  void _openSwitchCoordinator() {
    final plan = _plan;
    if (_busy || plan == null || !plan.isActive) return;
    unawaited(
      showCoordinatorSwitchSheet(
        context,
        serverAddress: widget.serverAddress,
        conversationId: widget.conversationId,
        currentModel: widget.currentModel,
        repository: widget.repository,
        onSwitched: (model, freshPlan, freshPmMode) {
          if (!mounted) return;
          if (freshPlan != null) {
            setState(() {
              _plan = freshPlan;
              _error = '';
            });
          }
          widget.onCoordinatorSwitched?.call(model, freshPlan, freshPmMode);
          widget.onChanged?.call();
        },
        onReconciled: (freshPlan, _) {
          if (!mounted) return;
          if (freshPlan != null) {
            setState(() => _plan = freshPlan);
            widget.onChanged?.call();
          }
        },
      ),
    );
  }

  @override
  void dispose() {
    _sub?.cancel();
    _eventSub?.cancel();
    _reconnectSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = reduceMotionOf(context);
    final dur = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 220);
    final plan = _plan;
    // Chỉ hiện khi kế hoạch còn hoạt động (chờ duyệt, đã duyệt, đang thực thi, đang kiểm chứng, cần sửa).
    // Xong thì chip ở lượt đã lập kế hoạch thay thế (xem canvas/pm_plans.dart).
    final show = plan != null && plan.isActive;

    return pmAnimatedSwap(
      context,
      !show
          ? const SizedBox.shrink(key: ValueKey('pm-plan-empty'))
          : Padding(
              key: ValueKey('pm-plan-${plan.planId}'),
              padding: const EdgeInsets.only(bottom: 6),
              child: _buildCard(context, plan, dur),
            ),
    );
  }

  Widget _buildCard(BuildContext context, PmPlan plan, Duration animDur) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final accent = switch (plan.status) {
      'completed' => context.status.success,
      'executing' || 'approved' || 'verifying' => scheme.primary,
      'needs_fix' => context.status.warning,
      'failed' || 'unresolved' => scheme.error,
      'cancelled' || 'rejected' => scheme.outline,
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
                  child: AnimatedSwitcher(
                    duration: animDur,
                    layoutBuilder: (currentChild, previousChildren) => Stack(
                      alignment: Alignment.centerLeft,
                      children: [...previousChildren, ?currentChild],
                    ),
                    child: Text(
                      plan.status == 'executing'
                          ? 'Kế hoạch PM đang chạy'
                          : 'Kế hoạch PM · ${plan.tasks.length} việc con (${plan.statusLabel})',
                      key: ValueKey(
                        'pm-plan-status-${plan.status}-${plan.verifyRound}',
                      ),
                      style: textTheme.labelLarge?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: scheme.onSurface,
                      ),
                      maxLines: plan.isChatLocking ? 3 : 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                if (plan.isActive)
                  IconButton(
                    key: const Key('pm-plan-switch-coordinator-btn'),
                    tooltip: 'Đổi điều phối viên',
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints(
                      minWidth: 32,
                      minHeight: 32,
                    ),
                    padding: const EdgeInsets.all(4),
                    onPressed: _busy || widget.cancelling
                        ? null
                        : _openSwitchCoordinator,
                    icon: const Icon(Icons.switch_account_rounded, size: 17),
                  ),
                if (MediaQuery.sizeOf(context).width < 480)
                  IconButton(
                    key: const Key('pm-plan-open-map'),
                    tooltip: 'Xem sơ đồ',
                    onPressed: _openMap,
                    icon: const Icon(Icons.hub_outlined, size: 17),
                    visualDensity: VisualDensity.compact,
                  )
                else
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
            if (_latestEventHint.isNotEmpty) ...[
              const SizedBox(height: 4),
              AnimatedSwitcher(
                duration: animDur,
                layoutBuilder: (currentChild, previousChildren) => Stack(
                  alignment: Alignment.centerLeft,
                  children: [...previousChildren, ?currentChild],
                ),
                child: Text(
                  _latestEventHint,
                  key: ValueKey('pm-plan-event-hint-$_latestEventHint'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.labelSmall?.copyWith(
                    color: accent,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (final t in plan.tasks.take(4))
                  InkWell(
                    key: ValueKey('pm-banner-task-chip-${t.id}'),
                    borderRadius: BorderRadius.circular(8),
                    onTap: () => unawaited(
                      showSubagentDetailSheet(
                        context,
                        source: SubagentDetailSource.pmTask(
                          plan: plan,
                          task: t,
                        ),
                        serverAddress: widget.serverAddress,
                        repository: SubagentRepository(
                          delegationRepository: widget.repository,
                        ),
                        planStream: widget.planStream,
                        connectEvents: widget.connectEvents,
                      ),
                    ),
                    child: Builder(
                      builder: (context) {
                        final isOpencode = isOpencodeModelId(t.assignedModel);
                        final brand = isOpencode
                            ? null
                            : AiBrand.ofModel(t.assignedModel);
                        final brandColor = isOpencode
                            ? opencodeBrandColor(context)
                            : brand?.color;
                        return Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color:
                                (brandColor ?? scheme.surfaceContainerHighest)
                                    .withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (isOpencode) ...[
                                OpencodeBrandIcon(size: 11, color: brandColor),
                                const SizedBox(width: 4),
                              ] else if (brand != null) ...[
                                AiBrandIcon(brand: brand, size: 11),
                                const SizedBox(width: 4),
                              ],
                              Flexible(
                                child: Text(
                                  '${t.id}: ${t.shortModelName}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: textTheme.labelSmall?.copyWith(
                                    fontWeight: FontWeight.w600,
                                    color: brandColor,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        );
                      },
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
            PmStepNotesSection(
              serverAddress: widget.serverAddress,
              plan: plan,
              repository: widget.repository,
              enabled: !_busy && !widget.cancelling,
              onPlan: _onNotePlan,
            ),
            if (_error.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                _error,
                style: textTheme.bodySmall?.copyWith(color: scheme.error),
              ),
            ],
            pmAnimatedSwap(
              context,
              (plan.isPendingApproval || _busy)
                  ? Padding(
                      key: ValueKey(
                        'pm-plan-actions-${_busy ? 'busy' : 'idle'}',
                      ),
                      padding: const EdgeInsets.only(top: 8),
                      child: _busy
                          ? Row(
                              children: [
                                const SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: ThrottledSpinner(strokeWidth: 2),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    _busyLabel,
                                    style: textTheme.bodySmall,
                                  ),
                                ),
                              ],
                            )
                          : Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                PmRevisionInfo(plan: plan),
                                const SizedBox(height: 4),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 6,
                                  children: [
                                    FilledButton.icon(
                                      key: const Key('pm-plan-approve-btn'),
                                      onPressed: _approve,
                                      icon: const Icon(
                                        Icons.play_arrow_rounded,
                                        size: 17,
                                      ),
                                      label: const Text('Duyệt & Chạy'),
                                    ),
                                    OutlinedButton(
                                      key: const Key('pm-plan-reject-btn'),
                                      onPressed: _reject,
                                      child: const Text('Từ chối'),
                                    ),
                                    if (plan.openNotes.isNotEmpty &&
                                        !plan.revisionRequested)
                                      OutlinedButton.icon(
                                        key: const Key(
                                          'pm-plan-send-notes-btn',
                                        ),
                                        onPressed: _requestRevision,
                                        icon: const Icon(
                                          Icons.rate_review_outlined,
                                          size: 16,
                                        ),
                                        label: const Text(
                                          'Gửi ghi chú cho điều phối viên',
                                        ),
                                      ),
                                  ],
                                ),
                              ],
                            ),
                    )
                  : _runningFooter(context, plan),
            ),
          ],
        ),
      ),
    );
  }

  Widget _runningFooter(BuildContext context, PmPlan plan) {
    final theme = Theme.of(context).textTheme;
    final cancel = widget.onCancelPlan;
    final progress =
        'Hoàn thành ${plan.lockCompletedCount}/${plan.lockTotalCount}';
    final running = plan.runningCount;
    return Padding(
      key: const Key('pm-plan-running'),
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.lock_outline_rounded,
                size: 15,
                color: context.status.warning,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Đang khóa nút PM, model và mức suy nghĩ.',
                  style: theme.bodySmall?.copyWith(
                    color: context.scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          SizedBox(
            width: double.infinity,
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              children: [
                pmAnimatedSwap(
                  context,
                  Text(
                    running > 0
                        ? '$progress · Đang thực thi $running'
                        : progress,
                    key: ValueKey('$progress-$running'),
                    style: theme.labelMedium?.copyWith(
                      color: context.scheme.onSurface,
                    ),
                  ),
                ),
                if (cancel != null)
                  TextButton.icon(
                    key: const Key('pm-plan-cancel-btn'),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      foregroundColor: context.scheme.error,
                    ),
                    onPressed: widget.cancelling
                        ? null
                        : () => cancel(plan.planId),
                    icon: widget.cancelling
                        ? const ThrottledSpinner(size: 14, strokeWidth: 2)
                        : const Icon(Icons.stop_circle_outlined, size: 16),
                    label: Text(
                      widget.cancelling ? 'Đang hủy…' : 'Hủy kế hoạch',
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
