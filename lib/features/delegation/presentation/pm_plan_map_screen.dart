import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/glass_scaffold.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';

/// Màn hình **Sơ đồ phân rã công việc (PM Mode)**: vẽ DAG từ mục tiêu chính → các wave task con
/// (kèm model dự kiến theo bảng Priority, cho phép đổi model trước khi duyệt) → bước kiểm chứng PM.
class PmPlanMapScreen extends StatefulWidget {
  const PmPlanMapScreen({
    super.key,
    required this.serverAddress,
    required this.initialPlan,
    this.repository = const DelegationRepository(),
    this.planStream,
  });

  final String serverAddress;
  final PmPlan initialPlan;
  final DelegationRepository repository;
  final Stream<dynamic>? planStream;

  @override
  State<PmPlanMapScreen> createState() => _PmPlanMapScreenState();
}

const double _pmNodeW = 292;
const double _pmNodeH = 152;
const double _pmColGap = 56;
const double _pmRowGap = 18;

class _PmPlanMapScreenState extends State<PmPlanMapScreen> {
  late PmPlan _plan = widget.initialPlan;
  List<String> _availableModels = const [];
  bool _busy = false;
  bool _autoApproveNext = false;
  String _busyLabel = '';
  String _error = '';
  final TransformationController _viewCtrl = TransformationController();
  StreamSubscription<dynamic>? _planSub;

  @override
  void initState() {
    super.initState();
    _autoApproveNext = widget.initialPlan.autoApproved;
    _subscribe();
    unawaited(_refresh());
    unawaited(_loadModels());
  }

  void _subscribe() {
    final stream = widget.planStream ?? AppDependencies.socket.on('pm:plan:update');
    _planSub = stream.listen((data) {
      if (!mounted || data is! Map) return;
      final raw = data['plan'];
      if (raw is! Map) return;
      final parsed = PmPlan.fromJson(Map<String, dynamic>.from(raw));
      if (parsed.planId == _plan.planId) {
        setState(() => _plan = parsed);
      }
    });
  }

  Future<void> _refresh() async {
    final fresh = await widget.repository.fetchLatestPlan(
      widget.serverAddress,
      planId: _plan.planId,
    );
    if (mounted && fresh != null) {
      setState(() => _plan = fresh);
    }
  }

  Future<void> _loadModels() async {
    final models = await widget.repository.fetchAvailableModels(
      widget.serverAddress,
    );
    if (mounted) {
      setState(() => _availableModels = models);
    }
  }

  @override
  void dispose() {
    _planSub?.cancel();
    _viewCtrl.dispose();
    super.dispose();
  }

  Future<void> _approve() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _busyLabel = 'Đang duyệt & khởi chạy…';
      _error = '';
    });
    final res = await widget.repository.approvePlan(
      widget.serverAddress,
      planId: _plan.planId,
      enableAutoApprove: _autoApproveNext ? true : null,
    );
    if (!mounted) return;
    final fresh = await widget.repository.fetchLatestPlan(
      widget.serverAddress,
      planId: _plan.planId,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _busyLabel = '';
      if (fresh != null) {
        _plan = fresh;
      } else if (res.plan != null) {
        _plan = res.plan!;
      }
      if (res.error != null) _error = res.error!;
    });
  }

  Future<void> _reject() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _busyLabel = 'Đang hủy kế hoạch…';
      _error = '';
    });
    final res = await widget.repository.rejectPlan(
      widget.serverAddress,
      planId: _plan.planId,
    );
    if (!mounted) return;
    final fresh = await widget.repository.fetchLatestPlan(
      widget.serverAddress,
      planId: _plan.planId,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _busyLabel = '';
      if (fresh != null) {
        _plan = fresh;
      } else if (res.plan != null) {
        _plan = res.plan!;
      }
      if (res.error != null) _error = res.error!;
    });
  }

  Future<void> _overrideModel(PmPlanTask task, String newModel) async {
    if (_busy || newModel == task.assignedModel) return;
    setState(() {
      _busy = true;
      _busyLabel = 'Đang đổi model…';
      _error = '';
    });
    final res = await widget.repository.overridePlanTaskModel(
      widget.serverAddress,
      planId: _plan.planId,
      planTaskId: task.id,
      model: newModel,
    );
    if (!mounted) return;
    final fresh = await widget.repository.fetchLatestPlan(
      widget.serverAddress,
      planId: _plan.planId,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _busyLabel = '';
      if (fresh != null) {
        _plan = fresh;
      } else if (res.plan != null) {
        _plan = res.plan!;
      }
      if (res.error != null) _error = res.error!;
    });
  }

  Future<void> _cancelTask(String taskId) async {
    if (_busy || taskId.isEmpty) return;
    setState(() {
      _busy = true;
      _busyLabel = 'Đang dừng sub-agent…';
      _error = '';
    });
    final err = await widget.repository.cancelTask(
      widget.serverAddress,
      taskId,
    );
    if (!mounted) return;
    await _refresh();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _busyLabel = '';
      if (err != null) _error = err;
    });
  }

  void _openTaskDetail(PmPlanTask task) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => _TaskDetailSheet(
        task: task,
        canEditModel: _plan.isPendingApproval && !_busy,
        availableModels: _availableModels,
        onChangeModel: (m) {
          Navigator.of(ctx).pop();
          unawaited(_overrideModel(task, m));
        },
        onCancelTask: task.taskId.isNotEmpty && task.status == 'running'
            ? () {
                Navigator.of(ctx).pop();
                unawaited(_cancelTask(task.taskId));
              }
            : null,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    // Nhóm task theo wave
    final maxWave = _plan.tasks.fold<int>(0, (m, t) => math.max(m, t.wave));
    final waves = <List<PmPlanTask>>[
      for (var w = 0; w <= maxWave; w++)
        _plan.tasks.where((t) => t.wave == w).toList(),
    ];
    final maxRows = waves.fold<int>(
      1,
      (m, list) => math.max(m, list.length),
    );
    final totalCols = waves.length + 2; // Goal + Waves + Verify
    final canvasW =
        48.0 + totalCols * _pmNodeW + (totalCols - 1) * _pmColGap;
    final canvasH =
        math.max(360.0, 48.0 + maxRows * _pmNodeH + (maxRows - 1) * _pmRowGap);

    final nodeRects = <String, Rect>{};
    final goalY = (canvasH - _pmNodeH) / 2;
    final goalRect = Rect.fromLTWH(24, goalY, _pmNodeW, _pmNodeH);
    nodeRects['__goal__'] = goalRect;

    for (var w = 0; w < waves.length; w++) {
      final list = waves[w];
      final colX = 24.0 + (w + 1) * (_pmNodeW + _pmColGap);
      final colH = list.length * _pmNodeH + (list.length - 1) * _pmRowGap;
      final startY = (canvasH - colH) / 2;
      for (var r = 0; r < list.length; r++) {
        nodeRects[list[r].id] = Rect.fromLTWH(
          colX,
          startY + r * (_pmNodeH + _pmRowGap),
          _pmNodeW,
          _pmNodeH,
        );
      }
    }

    final verifyX = 24.0 + (waves.length + 1) * (_pmNodeW + _pmColGap);
    final verifyRect = Rect.fromLTWH(verifyX, goalY, _pmNodeW, _pmNodeH);
    nodeRects['__verify__'] = verifyRect;

    // Xây cạnh nối Goal → wave 0, dependsOn → task, task lá → Verify
    final edges = <(Offset, Offset)>[];
    final dependedBy = <String>{};
    for (final t in _plan.tasks) {
      dependedBy.addAll(t.dependsOn);
    }
    for (final t in _plan.tasks) {
      final toRect = nodeRects[t.id]!;
      final to = Offset(toRect.left, toRect.center.dy);
      if (t.dependsOn.isEmpty) {
        edges.add((Offset(goalRect.right, goalRect.center.dy), to));
      } else {
        for (final dep in t.dependsOn) {
          final fromRect = nodeRects[dep];
          if (fromRect != null) {
            edges.add((Offset(fromRect.right, fromRect.center.dy), to));
          }
        }
      }
      if (!dependedBy.contains(t.id)) {
        edges.add((
          Offset(toRect.right, toRect.center.dy),
          Offset(verifyRect.left, verifyRect.center.dy),
        ));
      }
    }

    return GlassScreenScaffold(
      titleSpacing: 0,
      titleWidget: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text(
            'Sơ đồ phân rã PM',
            style: TextStyle(fontWeight: FontWeight.w700, fontSize: 17),
          ),
          Text(
            '${_plan.tasks.length} việc con · ${_plan.statusLabel}',
            style: TextStyle(
              fontSize: 11.5,
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
      actions: [
        IconButton(
          tooltip: 'Làm mới từ máy chủ',
          onPressed: _refresh,
          icon: const Icon(Icons.refresh_rounded, size: 20),
        ),
        IconButton(
          tooltip: 'Đặt lại góc nhìn',
          onPressed: () => _viewCtrl.value = Matrix4.identity(),
          icon: const Icon(Icons.fit_screen_rounded, size: 20),
        ),
      ],
      body: Column(
        children: [
          if (_error.isNotEmpty)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: scheme.errorContainer,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                _error,
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onErrorContainer,
                ),
              ),
            ),
          Expanded(
            child: InteractiveViewer(
              transformationController: _viewCtrl,
              constrained: false,
              boundaryMargin: const EdgeInsets.all(120),
              minScale: 0.3,
              maxScale: 2.0,
              child: SizedBox(
                width: canvasW,
                height: canvasH,
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: CustomPaint(
                        painter: _PlanEdgePainter(
                          edges: edges,
                          color: scheme.outlineVariant,
                        ),
                      ),
                    ),
                    // Root node: Mục tiêu chính
                    Positioned.fromRect(
                      rect: goalRect,
                      child: _StaticMapCard(
                        badge: 'MỤC TIÊU CHÍNH',
                        badgeColor: scheme.primary,
                        title: _plan.goal,
                        subtitle:
                            '${_plan.tasks.length} task · ${waves.length} wave',
                        icon: Icons.flag_rounded,
                        statusLabel: _plan.statusLabel,
                      ),
                    ),
                    // Task nodes theo wave
                    for (final task in _plan.tasks)
                      Positioned.fromRect(
                        rect: nodeRects[task.id]!,
                        child: _TaskNodeCard(
                          task: task,
                          onTap: () => _openTaskDetail(task),
                        ),
                      ),
                    // Verify node cuối
                    Positioned.fromRect(
                      rect: verifyRect,
                      child: _StaticMapCard(
                        badge: 'KIỂM CHỨNG PM',
                        badgeColor: context.status.success,
                        title: _plan.verificationSteps.isEmpty
                            ? 'Review diff & kiểm tra kết quả'
                            : _plan.verificationSteps.first,
                        subtitle: _plan.verificationSteps.length > 1
                            ? '+${_plan.verificationSteps.length - 1} bước kiểm chứng khác'
                            : 'Tự động gọi lại PM khi xong',
                        icon: Icons.verified_rounded,
                        statusLabel: _plan.status == 'completed'
                            ? 'Sẵn sàng chốt'
                            : 'Chờ các task',
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          // Thanh hành động phía dưới (chỉ khi chờ duyệt hoặc đang bận)
          if (_plan.isPendingApproval || _busy)
            Container(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHigh,
                border: Border(
                  top: BorderSide(
                    color: scheme.outlineVariant.withValues(alpha: 0.4),
                  ),
                ),
              ),
              child: SafeArea(
                top: false,
                child: Row(
                  children: [
                    if (_busy) ...[
                      const SizedBox(
                        width: 16,
                        height: 16,
                        child: ThrottledSpinner(strokeWidth: 2),
                      ),
                      const SizedBox(width: 8),
                      Expanded(child: Text(_busyLabel)),
                    ] else ...[
                      Checkbox(
                        value: _autoApproveNext,
                        onChanged: (v) =>
                            setState(() => _autoApproveNext = v ?? false),
                      ),
                      Flexible(
                        child: Text(
                          'Tự duyệt các kế hoạch sau',
                          style: textTheme.bodySmall,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const Spacer(),
                      OutlinedButton(
                        key: const Key('pm-plan-map-reject'),
                        onPressed: _reject,
                        child: const Text('Từ chối'),
                      ),
                      const SizedBox(width: 10),
                      FilledButton.icon(
                        key: const Key('pm-plan-map-approve'),
                        onPressed: _approve,
                        icon: const Icon(Icons.play_arrow_rounded, size: 18),
                        label: const Text('Duyệt & Chạy'),
                      ),
                    ],
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _StaticMapCard extends StatelessWidget {
  const _StaticMapCard({
    required this.badge,
    required this.badgeColor,
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.statusLabel,
  });

  final String badge;
  final Color badgeColor;
  final String title;
  final String subtitle;
  final IconData icon;
  final String statusLabel;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    return Material(
      color: scheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: badgeColor.withValues(alpha: 0.6), width: 1.4),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, size: 16, color: badgeColor),
                const SizedBox(width: 6),
                Text(
                  badge,
                  style: textTheme.labelSmall?.copyWith(
                    fontWeight: FontWeight.w800,
                    color: badgeColor,
                    letterSpacing: 0.5,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Expanded(
              child: Text(
                title,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            Text(
              '$subtitle · $statusLabel',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TaskNodeCard extends StatelessWidget {
  const _TaskNodeCard({required this.task, required this.onTap});

  final PmPlanTask task;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final dotColor = switch (task.status) {
      'completed' => context.status.success,
      'running' => scheme.primary,
      'failed' || 'interrupted' => scheme.error,
      'cancelled' => scheme.outline,
      _ => context.status.warning,
    };

    return Material(
      key: ValueKey('pm-plan-node-${task.id}'),
      color: scheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: dotColor.withValues(alpha: 0.55), width: 1.1),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.primaryContainer,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      task.id,
                      style: textTheme.labelSmall?.copyWith(
                        fontWeight: FontWeight.w800,
                        color: scheme.onPrimaryContainer,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      task.role,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  if (task.status == 'running')
                    const SizedBox(
                      width: 12,
                      height: 12,
                      child: ThrottledSpinner(strokeWidth: 1.8),
                    )
                  else
                    Icon(Icons.circle, size: 9, color: dotColor),
                  const SizedBox(width: 4),
                  Text(
                    task.statusLabel,
                    style: textTheme.labelSmall?.copyWith(
                      color: dotColor,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Expanded(
                child: Text(
                  task.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: task.providerLabel == 'Claude'
                          ? scheme.tertiaryContainer
                          : scheme.secondaryContainer,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      '${task.priorityRank != null ? '#${task.priorityRank} ' : ''}${task.providerLabel} · ${task.shortModelName}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (task.scopeFiles.isNotEmpty)
                    Text(
                      '${task.scopeFiles.length} file',
                      style: textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PlanEdgePainter extends CustomPainter {
  const _PlanEdgePainter({required this.edges, required this.color});

  final List<(Offset, Offset)> edges;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.6
      ..style = PaintingStyle.stroke;
    for (final (from, to) in edges) {
      final midX = (from.dx + to.dx) / 2;
      final path = Path()
        ..moveTo(from.dx, from.dy)
        ..cubicTo(midX, from.dy, midX, to.dy, to.dx, to.dy);
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _PlanEdgePainter oldDelegate) =>
      oldDelegate.edges.length != edges.length || oldDelegate.color != color;
}

class _TaskDetailSheet extends StatelessWidget {
  const _TaskDetailSheet({
    required this.task,
    required this.canEditModel,
    required this.availableModels,
    required this.onChangeModel,
    this.onCancelTask,
  });

  final PmPlanTask task;
  final bool canEditModel;
  final List<String> availableModels;
  final ValueChanged<String> onChangeModel;
  final VoidCallback? onCancelTask;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final scheme = context.scheme;
    final modelChoices = {
      if (task.assignedModel.isNotEmpty) task.assignedModel,
      ...availableModels,
    }.toList();

    return SafeArea(
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.65,
        maxChildSize: 0.92,
        builder: (_, ctrl) => ListView(
          controller: ctrl,
          padding: const EdgeInsets.fromLTRB(18, 4, 18, 24),
          children: [
            Text(
              '${task.id} · ${task.title}',
              style: textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Vai trò: ${task.role} · Wave ${task.wave + 1} · Độ phức tạp: ${task.complexityLabel} · ${task.statusLabel}',
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 14),
            if (canEditModel && modelChoices.isNotEmpty) ...[
              Text(
                'Model thực thi (có thể đổi trước khi duyệt)',
                style: textTheme.labelLarge,
              ),
              const SizedBox(height: 6),
              DropdownButtonFormField<String>(
                initialValue: task.assignedModel.isNotEmpty
                    ? task.assignedModel
                    : modelChoices.first,
                isExpanded: true,
                decoration: const InputDecoration(
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
                items: [
                  for (final m in modelChoices)
                    DropdownMenuItem(value: m, child: Text(m)),
                ],
                onChanged: (v) {
                  if (v != null) onChangeModel(v);
                },
              ),
              const SizedBox(height: 14),
            ] else ...[
              Text(
                'Model giao việc: ${task.assignedModel}',
                style: textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 12),
            ],
            if (task.dependsOn.isNotEmpty) ...[
              Text('Phụ thuộc: ${task.dependsOn.join(', ')}',
                  style: textTheme.bodySmall),
              const SizedBox(height: 10),
            ],
            if (task.scopeFiles.isNotEmpty) ...[
              Text('Phạm vi file (${task.scopeFiles.length})',
                  style: textTheme.labelLarge),
              const SizedBox(height: 4),
              for (final f in task.scopeFiles)
                Text('• $f', style: textTheme.bodySmall),
              const SizedBox(height: 12),
            ],
            Text('Yêu cầu chi tiết', style: textTheme.labelLarge),
            const SizedBox(height: 4),
            SelectableText(task.prompt, style: textTheme.bodySmall),
            if (task.acceptanceCriteria.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text('Tiêu chí nghiệm thu', style: textTheme.labelLarge),
              const SizedBox(height: 4),
              for (final c in task.acceptanceCriteria)
                Text('✓ $c', style: textTheme.bodySmall),
            ],
            if (task.summary.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text('Tóm tắt kết quả', style: textTheme.labelLarge),
              const SizedBox(height: 4),
              SelectableText(task.summary, style: textTheme.bodySmall),
            ],
            if (task.error.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(
                'Lỗi: ${task.error}',
                style: textTheme.bodySmall?.copyWith(color: scheme.error),
              ),
            ],
            if (onCancelTask != null) ...[
              const SizedBox(height: 16),
              FilledButton.tonalIcon(
                onPressed: onCancelTask,
                icon: const Icon(Icons.stop_circle_outlined),
                label: const Text('Hủy sub-agent này'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
