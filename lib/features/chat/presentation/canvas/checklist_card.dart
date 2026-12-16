part of '../chat_canvas_view.dart';

/// Bảng checklist hiển thị trạng thái mới nhất của tool `update_steps`
/// ở cuối mỗi phần phản hồi của AI.
class _UpdateStepsChecklistCard extends StatefulWidget {
  const _UpdateStepsChecklistCard({
    super.key,
    required this.steps,
    required this.isTurnActive,
  });

  final List<ChecklistStepItem> steps;
  final bool isTurnActive;

  @override
  State<_UpdateStepsChecklistCard> createState() =>
      _UpdateStepsChecklistCardState();
}

class _UpdateStepsChecklistCardState extends State<_UpdateStepsChecklistCard> {
  bool _expanded = true;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final reduceMotion = reduceMotionOf(context);
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;

    final totalCount = widget.steps.length;
    var doneCount = 0;
    var inProgressCount = 0;
    var failedCount = 0;
    for (final item in widget.steps) {
      if (item.isDone) doneCount++;
      if (item.isInProgress) inProgressCount++;
      if (item.isFailed) failedCount++;
    }

    final allFinished = widget.steps.every((s) => s.isDone || s.isSkipped);
    final Color statusColor;
    final String summaryLabel;
    if (inProgressCount > 0) {
      statusColor = colorScheme.primary;
      summaryLabel = '$doneCount/$totalCount • $inProgressCount đang làm';
    } else if (failedCount > 0) {
      statusColor = colorScheme.error;
      summaryLabel = '$doneCount/$totalCount • $failedCount lỗi';
    } else if (allFinished) {
      statusColor = context.status.success;
      summaryLabel = '$doneCount/$totalCount xong';
    } else {
      statusColor = colorScheme.onSurfaceVariant;
      summaryLabel = '$doneCount/$totalCount xong';
    }

    final double progress = totalCount > 0 ? (doneCount / totalCount) : 0.0;
    final animDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 200);

    return Container(
      decoration: BoxDecoration(
        color: highContrast
            ? colorScheme.surfaceContainerHigh
            : colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: inProgressCount > 0
              ? colorScheme.primary.withValues(
                  alpha: highContrast ? 0.85 : 0.38,
                )
              : colorScheme.outlineVariant,
          width: 0.9,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            borderRadius: BorderRadius.vertical(
              top: const Radius.circular(12),
              bottom: Radius.circular(_expanded ? 0 : 12),
            ),
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Icon(
                    Icons.checklist_rounded,
                    size: 16,
                    color: inProgressCount > 0
                        ? colorScheme.primary
                        : (allFinished
                              ? context.status.success
                              : colorScheme.primary),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      inProgressCount > 0
                          ? 'Tiến độ thực hiện'
                          : 'Các bước thực hiện',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelMedium?.copyWith(
                        fontWeight: FontWeight.w800,
                        color: colorScheme.onSurface,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: statusColor.withValues(
                        alpha: isDark ? 0.16 : 0.11,
                      ),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      summaryLabel,
                      style: textTheme.labelSmall?.copyWith(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: statusColor,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    _expanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 18,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
          LayoutBuilder(
            builder: (context, constraints) {
              return Container(
                height: 2,
                color: colorScheme.outlineVariant.withValues(alpha: 0.45),
                alignment: Alignment.centerLeft,
                child: AnimatedContainer(
                  duration: animDuration,
                  curve: Curves.easeOutCubic,
                  height: 2,
                  width: constraints.maxWidth * progress.clamp(0.0, 1.0),
                  color: allFinished
                      ? context.status.success
                      : (failedCount > 0 && inProgressCount == 0
                            ? colorScheme.error
                            : colorScheme.primary),
                ),
              );
            },
          ),
          if (reduceMotion)
            (_expanded
                ? _buildChecklistBody(animDuration)
                : const SizedBox.shrink())
          else
            AnimatedSize(
              duration: animDuration,
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: _expanded
                  ? _buildChecklistBody(animDuration)
                  : const SizedBox.shrink(),
            ),
        ],
      ),
    );
  }

  Widget _buildChecklistBody(Duration animDuration) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < widget.steps.length; i++)
            _ChecklistStepRow(
              index: i,
              item: widget.steps[i],
              isTurnActive: widget.isTurnActive,
              isLast: i == widget.steps.length - 1,
              animDuration: animDuration,
            ),
        ],
      ),
    );
  }
}

class _ChecklistStepRow extends StatelessWidget {
  const _ChecklistStepRow({
    required this.index,
    required this.item,
    required this.isTurnActive,
    required this.isLast,
    required this.animDuration,
  });

  final int index;
  final ChecklistStepItem item;
  final bool isTurnActive;
  final bool isLast;
  final Duration animDuration;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;

    final Color rowBg;
    final Color? rowBorder;
    if (item.isInProgress) {
      rowBg = colorScheme.primary.withValues(
        alpha: highContrast ? 0.18 : (isDark ? 0.12 : 0.08),
      );
      rowBorder = colorScheme.primary.withValues(
        alpha: highContrast ? 0.75 : 0.30,
      );
    } else if (item.isFailed) {
      rowBg = colorScheme.error.withValues(
        alpha: highContrast ? 0.16 : (isDark ? 0.10 : 0.07),
      );
      rowBorder = colorScheme.error.withValues(
        alpha: highContrast ? 0.75 : 0.28,
      );
    } else {
      rowBg = Colors.transparent;
      rowBorder = null;
    }

    final Color titleColor;
    final FontWeight titleWeight;
    final TextDecoration? titleDecoration;
    switch (item.status) {
      case ChecklistStepStatus.inProgress:
        titleColor = colorScheme.onSurface;
        titleWeight = FontWeight.w700;
        titleDecoration = null;
      case ChecklistStepStatus.done:
        titleColor = colorScheme.onSurface.withValues(alpha: 0.90);
        titleWeight = FontWeight.w500;
        titleDecoration = null;
      case ChecklistStepStatus.failed:
        titleColor = colorScheme.error;
        titleWeight = FontWeight.w600;
        titleDecoration = null;
      case ChecklistStepStatus.skipped:
        titleColor = colorScheme.onSurfaceVariant.withValues(alpha: 0.75);
        titleWeight = FontWeight.w400;
        titleDecoration = TextDecoration.lineThrough;
      case ChecklistStepStatus.pending:
        titleColor = colorScheme.onSurfaceVariant;
        titleWeight = FontWeight.w500;
        titleDecoration = null;
    }

    return Padding(
      padding: EdgeInsets.only(bottom: isLast ? 0 : 4),
      child: AnimatedContainer(
        duration: animDuration,
        curve: Curves.easeOutCubic,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: rowBg,
          borderRadius: BorderRadius.circular(8),
          border: rowBorder != null
              ? Border.all(color: rowBorder, width: 0.8)
              : null,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1.5),
              child: SizedBox(
                width: 17,
                height: 17,
                child: Center(child: _buildStatusIcon(context, colorScheme)),
              ),
            ),
            const SizedBox(width: 8),
            Padding(
              padding: const EdgeInsets.only(top: 1.5),
              child: Text(
                '${index + 1}.',
                style: textTheme.labelSmall?.copyWith(
                  fontFamily: 'monospace',
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: item.isInProgress
                      ? colorScheme.primary
                      : colorScheme.onSurfaceVariant.withValues(alpha: 0.8),
                ),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    item.title,
                    style: textTheme.bodySmall?.copyWith(
                      fontSize: 12.5,
                      height: 1.38,
                      color: titleColor,
                      fontWeight: titleWeight,
                      decoration: titleDecoration,
                    ),
                  ),
                  if (item.isInProgress &&
                      item.activeForm.isNotEmpty &&
                      item.activeForm != item.title)
                    Padding(
                      padding: const EdgeInsets.only(top: 1.5),
                      child: Text(
                        item.activeForm,
                        style: textTheme.labelSmall?.copyWith(
                          fontSize: 11,
                          color: colorScheme.primary,
                          fontStyle: FontStyle.italic,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            if (_badgeLabel != null) ...[
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: _badgeColor(colorScheme)
                      .withValues(alpha: isDark ? 0.18 : 0.11),
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Text(
                  _badgeLabel!,
                  style: textTheme.labelSmall?.copyWith(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: _badgeColor(colorScheme),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildStatusIcon(BuildContext context, ColorScheme colorScheme) {
    switch (item.status) {
      case ChecklistStepStatus.done:
        return Icon(
          Icons.check_circle_rounded,
          size: 16,
          color: context.status.success,
        );
      case ChecklistStepStatus.inProgress:
        if (isTurnActive) {
          return SizedBox(
            width: 13.5,
            height: 13.5,
            child: ThrottledSpinner(strokeWidth: 2, color: colorScheme.primary),
          );
        }
        return Icon(
          Icons.timelapse_rounded,
          size: 16,
          color: colorScheme.primary,
        );
      case ChecklistStepStatus.failed:
        return Icon(Icons.error_rounded, size: 16, color: colorScheme.error);
      case ChecklistStepStatus.skipped:
        return Icon(
          Icons.remove_circle_outline_rounded,
          size: 15.5,
          color: colorScheme.onSurfaceVariant.withValues(alpha: 0.72),
        );
      case ChecklistStepStatus.pending:
        return Icon(
          Icons.radio_button_unchecked_rounded,
          size: 15.5,
          color: colorScheme.onSurfaceVariant.withValues(alpha: 0.65),
        );
    }
  }

  String? get _badgeLabel {
    switch (item.status) {
      case ChecklistStepStatus.inProgress:
        return 'Đang làm';
      case ChecklistStepStatus.failed:
        return 'Lỗi';
      case ChecklistStepStatus.skipped:
        return 'Bỏ qua';
      case ChecklistStepStatus.done:
      case ChecklistStepStatus.pending:
        return null;
    }
  }

  Color _badgeColor(ColorScheme colorScheme) {
    switch (item.status) {
      case ChecklistStepStatus.inProgress:
        return colorScheme.primary;
      case ChecklistStepStatus.failed:
        return colorScheme.error;
      case ChecklistStepStatus.skipped:
      case ChecklistStepStatus.done:
      case ChecklistStepStatus.pending:
        return colorScheme.onSurfaceVariant;
    }
  }
}
