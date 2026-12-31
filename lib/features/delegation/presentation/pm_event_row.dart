import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';

/// Biểu tượng và màu ngữ nghĩa cho từng loại sự kiện PM.
({IconData icon, Color color}) pmEventVisual(
  BuildContext context,
  PmEvent event,
) {
  final scheme = context.scheme;
  final status = context.status;
  return switch (event.kind) {
    'plan_approved' => (
      icon: Icons.check_circle_outline_rounded,
      color: status.success,
    ),
    'plan_rejected' => (icon: Icons.cancel_outlined, color: scheme.error),
    'task_started' => (
      icon: Icons.play_circle_outline_rounded,
      color: scheme.primary,
    ),
    'task_completed' => (icon: Icons.task_alt_rounded, color: status.success),
    'task_failed' => (icon: Icons.error_outline_rounded, color: scheme.error),
    'task_blocked' => (icon: Icons.block_rounded, color: status.warning),
    'task_fallback' => (icon: Icons.swap_horiz_rounded, color: status.warning),
    'task_cancelled' => (
      icon: Icons.stop_circle_outlined,
      color: scheme.outline,
    ),
    'task_superseded' => (
      icon: Icons.autorenew_rounded,
      color: scheme.tertiary,
    ),
    'task_skipped' => (icon: Icons.skip_next_rounded, color: scheme.outline),
    'decision_required' => (icon: Icons.gavel_rounded, color: status.warning),
    'verify_requested' => (
      icon: Icons.verified_outlined,
      color: scheme.primary,
    ),
    'plan_closed' => switch (event.planClosed.verdict) {
      'pass' => (icon: Icons.verified_rounded, color: status.success),
      'unresolved' => (icon: Icons.warning_amber_rounded, color: scheme.error),
      'rejected' => (icon: Icons.cancel_outlined, color: scheme.error),
      'cancelled' => (icon: Icons.stop_circle_outlined, color: scheme.outline),
      _ => (icon: Icons.flag_outlined, color: scheme.onSurfaceVariant),
    },
    'coordinator_changed' => (
      icon: Icons.switch_account_rounded,
      color: scheme.primary,
    ),
    'plan_revision_requested' => (
      icon: Icons.rate_review_outlined,
      color: status.warning,
    ),
    'plan_revised' => (icon: Icons.edit_note_rounded, color: scheme.primary),
    'health_check' => (
      icon: Icons.monitor_heart_outlined,
      color: _hasStalled(event) ? status.warning : scheme.onSurfaceVariant,
    ),
    _ => (icon: Icons.bolt_rounded, color: scheme.onSurfaceVariant),
  };
}

bool _hasStalled(PmEvent event) {
  final raw = event.payload['stalledTasks'];
  return raw is List && raw.isNotEmpty;
}

/// Nhãn dòng sự kiện. Hai sự kiện sửa kế hoạch nói rõ ai làm gì; còn lại dùng nhãn chung.
String pmEventRowLabel(PmEvent event) {
  switch (event.kind) {
    case 'plan_revision_requested':
      return 'Bạn đã gửi ghi chú sửa kế hoạch';
    case 'plan_revised':
      final raw = event.payload['revision'];
      final n = raw is num ? raw.toInt() : int.tryParse('${raw ?? ''}') ?? 0;
      return n > 0
          ? 'Điều phối viên đã sửa kế hoạch (lần $n)'
          : 'Điều phối viên đã sửa kế hoạch';
    default:
      return event.displayLabel;
  }
}

String _formatEventTime(String raw, DateTime? fallback) {
  final dt = (raw.trim().isEmpty ? fallback : DateTime.tryParse(raw.trim()))
      ?.toLocal();
  if (dt == null) return '';
  final hh = dt.hour.toString().padLeft(2, '0');
  final mm = dt.minute.toString().padLeft(2, '0');
  final ss = dt.second.toString().padLeft(2, '0');
  return '$hh:$mm:$ss';
}

/// Dòng sự kiện PM gọn dùng trong lượt AI của chat (bước `PM_EVENT`) hoặc trong nhật ký sự kiện.
/// Có thể truyền trực tiếp [event], danh sách [events], hoặc JSON thô [stepContent].
class PmEventRow extends StatelessWidget {
  const PmEventRow({
    super.key,
    this.event,
    this.events,
    this.stepContent,
    this.stepIndex,
    this.timestamp,
    this.initiallyExpanded = false,
  });

  final PmEvent? event;
  final List<PmEvent>? events;
  final String? stepContent;
  final int? stepIndex;
  final DateTime? timestamp;
  final bool initiallyExpanded;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    if (event != null) {
      return _SinglePmEventTile(
        event: event!,
        fallbackTimestamp: timestamp,
        initiallyExpanded: initiallyExpanded,
      );
    }

    final parsed = events != null
        ? (events: events!, error: null)
        : PmEvent.parseListFromJson(stepContent ?? '');

    if (parsed.error != null) {
      return Container(
        key: const Key('pm-event-parse-error'),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: scheme.errorContainer.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: scheme.error.withValues(alpha: 0.45)),
        ),
        child: Row(
          children: [
            Icon(Icons.error_outline_rounded, size: 16, color: scheme.error),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                parsed.error!,
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onErrorContainer,
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (parsed.events.isEmpty) {
      return Container(
        key: const Key('pm-event-empty'),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest.withValues(alpha: 0.4),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: scheme.outlineVariant.withValues(alpha: 0.5),
          ),
        ),
        child: Row(
          children: [
            Icon(
              Icons.info_outline_rounded,
              size: 16,
              color: scheme.onSurfaceVariant,
            ),
            const SizedBox(width: 8),
            Text(
              'Không có sự kiện PM.',
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    }

    if (parsed.events.length == 1) {
      return _SinglePmEventTile(
        event: parsed.events.first,
        fallbackTimestamp: timestamp,
        initiallyExpanded: initiallyExpanded,
      );
    }

    return Container(
      key: stepIndex != null
          ? ValueKey('pm-event-group-$stepIndex')
          : const Key('pm-event-group'),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.25),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.45),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 4),
            child: Text(
              '${parsed.events.length} sự kiện PM',
              style: textTheme.labelSmall?.copyWith(
                color: scheme.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          for (var i = 0; i < parsed.events.length; i++) ...[
            if (i > 0) const SizedBox(height: 4),
            _SinglePmEventTile(
              event: parsed.events[i],
              fallbackTimestamp: timestamp,
              initiallyExpanded: initiallyExpanded,
            ),
          ],
        ],
      ),
    );
  }
}

class _SinglePmEventTile extends StatefulWidget {
  const _SinglePmEventTile({
    required this.event,
    this.fallbackTimestamp,
    this.initiallyExpanded = false,
  });

  final PmEvent event;
  final DateTime? fallbackTimestamp;
  final bool initiallyExpanded;

  @override
  State<_SinglePmEventTile> createState() => _SinglePmEventTileState();
}

class _SinglePmEventTileState extends State<_SinglePmEventTile> {
  late bool _expanded = widget.initiallyExpanded;
  bool _recommendationsExpanded = false;

  @override
  void didUpdateWidget(covariant _SinglePmEventTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.event.seq != widget.event.seq ||
        oldWidget.event.planId != widget.event.planId) {
      _recommendationsExpanded = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final event = widget.event;
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final visual = pmEventVisual(context, event);
    final timeText = _formatEventTime(
      event.createdAt,
      widget.fallbackTimestamp,
    );
    final reduceMotion = reduceMotionOf(context);
    const animDuration = Duration(milliseconds: 200);
    final details = _buildDetailChildren(context, event, reduceMotion);
    final hasDetails = details.isNotEmpty;
    final detailContent = hasDetails && _expanded
        ? Container(
            key: ValueKey('pm-event-detail-${event.seq}'),
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(34, 0, 10, 9),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: details,
            ),
          )
        : const SizedBox.shrink();
    final rowKey = ValueKey('pm-event-row-${event.seq}-${event.kind}');

    return Container(
      key: rowKey,
      decoration: BoxDecoration(
        color: visual.color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: visual.color.withValues(alpha: 0.35),
          width: 0.9,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            key: ValueKey('pm-event-toggle-${event.seq}'),
            borderRadius: BorderRadius.circular(10),
            onTap: hasDetails
                ? () => setState(() => _expanded = !_expanded)
                : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              child: Row(
                children: [
                  Icon(visual.icon, size: 16, color: visual.color),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      pmEventRowLabel(event),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodySmall?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                  if (timeText.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    Text(
                      timeText,
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                  if (event.seq > 0) ...[
                    const SizedBox(width: 6),
                    Text(
                      '#${event.seq}',
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                  if (hasDetails) ...[
                    const SizedBox(width: 4),
                    Icon(
                      _expanded
                          ? Icons.expand_less_rounded
                          : Icons.expand_more_rounded,
                      size: 16,
                      color: scheme.onSurfaceVariant,
                    ),
                  ],
                ],
              ),
            ),
          ),
          // Giảm chuyển động: đổi ngay, không dùng AnimatedSize với Duration.zero
          // (Flutter báo lỗi RenderAnimatedSize tự làm bẩn layout).
          if (reduceMotion)
            detailContent
          else
            AnimatedSize(
              duration: animDuration,
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: detailContent,
            ),
        ],
      ),
    );
  }

  List<Widget> _buildDetailChildren(
    BuildContext context,
    PmEvent event,
    bool reduceMotion,
  ) {
    const animDuration = Duration(milliseconds: 200);
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final out = <Widget>[];

    void addLine(String label, String value, {Color? color}) {
      final trimmed = value.trim();
      if (trimmed.isEmpty) return;
      out.add(
        Padding(
          padding: const EdgeInsets.only(top: 3),
          child: SelectableText.rich(
            TextSpan(
              style: textTheme.bodySmall?.copyWith(
                color: color ?? scheme.onSurfaceVariant,
              ),
              children: [
                TextSpan(
                  text: '$label: ',
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    color: color ?? scheme.onSurface,
                  ),
                ),
                TextSpan(text: trimmed),
              ],
            ),
          ),
        ),
      );
    }

    void addList(String label, List<String> items, {Color? color}) {
      if (items.isEmpty) return;
      addLine(label, items.join(', '), color: color);
    }

    switch (event.kind) {
      case 'task_completed':
        final p = event.taskCompleted;
        addLine('Tiêu đề', p.title);
        if (p.durationSecs > 0) addLine('Thời lượng', '${p.durationSecs} giây');
        addLine('Tóm tắt', p.summary);
        addList('File đã sửa', p.filesModified);
        final report = p.report;
        if (report != null) {
          addLine('Báo cáo', report.status);
          if (report.summary.trim() != p.summary.trim()) {
            addLine('Chi tiết báo cáo', report.summary);
          }
          addList('File thay đổi', report.filesChanged);
          addList('Kiểm tra', report.checks);
          addList('Vấn đề', report.issues, color: scheme.error);
        }
      case 'task_failed':
        final p = event.taskFailed;
        addLine('Tiêu đề', p.title);
        if (p.model.isNotEmpty) addLine('Model', shortPmModelName(p.model));
        addLine(
          'Loại lỗi',
          pmFailureKindLabel(p.failureKind),
          color: scheme.error,
        );
        addLine('Chi tiết lỗi', p.error, color: scheme.error);
        if (p.quotaHint.isNotEmpty) {
          out.add(
            Padding(
              key: ValueKey('pm-event-quota-hint-${event.seq}'),
              padding: const EdgeInsets.only(top: 3),
              child: Text(
                p.quotaHint,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: textTheme.bodySmall?.copyWith(
                  color: context.status.warning,
                ),
              ),
            ),
          );
        }
        if (p.recommendations.isNotEmpty) {
          final totalRecs = p.recommendations.length;
          final hasMoreRecs = totalRecs > 3;
          final visibleRecs = _recommendationsExpanded || !hasMoreRecs
              ? p.recommendations
              : p.recommendations.take(3).toList(growable: false);
          final recList = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final rec in visibleRecs)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '• ',
                        style: textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      Expanded(
                        child: Text(
                          rec,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          );
          out.add(
            Padding(
              key: ValueKey('pm-event-recommendations-${event.seq}'),
              padding: const EdgeInsets.only(top: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Khuyến nghị:',
                    style: textTheme.bodySmall?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurface,
                    ),
                  ),
                  // Giảm chuyển động: đổi ngay, không dùng AnimatedSize với Duration.zero
                  // (Flutter báo lỗi RenderAnimatedSize tự làm bẩn layout).
                  if (reduceMotion)
                    recList
                  else
                    AnimatedSize(
                      duration: animDuration,
                      curve: Curves.easeOutCubic,
                      alignment: Alignment.topCenter,
                      child: recList,
                    ),
                  if (hasMoreRecs)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: TextButton(
                        key: ValueKey(
                          'pm-event-recommendations-toggle-${event.seq}',
                        ),
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 2,
                          ),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          foregroundColor: scheme.primary,
                        ),
                        onPressed: () => setState(
                          () => _recommendationsExpanded =
                              !_recommendationsExpanded,
                        ),
                        child: Text(
                          _recommendationsExpanded
                              ? 'Thu gọn'
                              : 'Xem thêm ${totalRecs - 3} khuyến nghị',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.labelSmall?.copyWith(
                            color: scheme.primary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          );
        }
        if (p.fixHint.isNotEmpty) {
          out.add(
            Padding(
              key: ValueKey('pm-event-fix-hint-${event.seq}'),
              padding: const EdgeInsets.only(top: 3),
              child: Text(
                p.fixHint,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          );
        }
        if (p.maxTaskRetries > 0 || p.retriesUsed > 0) {
          addLine('Số lần thử lại', '${p.retriesUsed}/${p.maxTaskRetries}');
        }
        addList(
          'Lịch sử fallback',
          p.fallbackHistory.map(shortPmModelName).toList(),
        );
        if (p.partial != null && !p.partial!.isEmpty) {
          addLine('Kết quả dở dang', p.partial!.summary);
          addList('File dở dang', p.partial!.filesModified);
        }
        addList('Tùy chọn xử lý', p.options);
        addList(
          'Model gợi ý',
          p.suggestedModels.map(shortPmModelName).toList(),
        );
      case 'decision_required':
        final p = event.decisionRequired;
        if (p.deadlineAt.isNotEmpty) addLine('Hạn quyết định', p.deadlineAt);
        for (final item in p.pending) {
          final id = item.planTaskId.isNotEmpty ? item.planTaskId : item.taskId;
          final fk = pmFailureKindLabel(item.failureKind);
          final err = item.error.trim();
          addLine(
            id.isEmpty ? 'Task chờ' : id,
            err.isEmpty ? fk : '$fk — $err',
            color: context.status.warning,
          );
        }
      case 'verify_requested':
        final p = event.verifyRequested;
        if (p.round > 0) {
          addLine(
            'Vòng kiểm chứng',
            p.maxVerifyRounds > 0
                ? '${p.round}/${p.maxVerifyRounds}'
                : '${p.round}',
          );
        }
        addList('Task', p.tasks);
        addList('File đã sửa', p.filesModified);
        addList('Bước kiểm chứng', p.verificationSteps);
        addList('Task lỗi', p.failedTasks, color: scheme.error);
      case 'plan_closed':
        final p = event.planClosed;
        addLine('Kết luận', pmVerdictLabel(p.verdict));
        addLine('Ghi chú', p.notes);
        addList('Task lỗi', p.failedTasks, color: scheme.error);
      case 'coordinator_changed':
        final p = event.coordinatorChanged;
        if (p.from.trim().isNotEmpty) {
          addLine('Từ', shortPmModelName(p.from));
        }
        if (p.to.trim().isNotEmpty) {
          addLine('Sang', shortPmModelName(p.to));
        }
        addLine('Lý do', p.reason);
      default:
        for (final entry in event.payload.entries) {
          final v = entry.value;
          if (v == null) continue;
          if (v is List) {
            if (v.isNotEmpty) addLine(entry.key, v.join(', '));
          } else if (v is! Map) {
            final text = '$v'.trim();
            if (text.isNotEmpty) addLine(entry.key, text);
          }
        }
    }

    return out;
  }
}
