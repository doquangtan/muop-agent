import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/glass_scaffold.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/coordinator_switch_sheet.dart';
import 'package:muop_agent/features/delegation/presentation/pm_event_log_sheet.dart';
import 'package:muop_agent/features/delegation/presentation/pm_plan_layout.dart';
import 'package:muop_agent/features/subagents/data/subagent_repository.dart';
import 'package:muop_agent/features/subagents/domain/subagent_detail_models.dart';
import 'package:muop_agent/features/subagents/domain/subagent_model_parser.dart';
import 'package:muop_agent/features/subagents/presentation/subagent_detail_sheet.dart';

/// Màn hình **Sơ đồ phân rã công việc (PM Mode)**: vẽ DAG từ mục tiêu chính → các wave task con
/// (kèm model dự kiến theo bảng Priority, cho phép đổi model trước khi duyệt) → bước kiểm chứng PM.
class PmPlanMapScreen extends StatefulWidget {
  const PmPlanMapScreen({
    super.key,
    required this.serverAddress,
    required this.initialPlan,
    this.repository = const DelegationRepository(),
    this.planStream,
    this.childStream,
    this.eventStream,
    this.connectEvents,
    this.isPeerSession = false,
    this.currentModel = '',
    this.onCoordinatorSwitched,
  });

  final String serverAddress;
  final PmPlan initialPlan;
  final DelegationRepository repository;
  final Stream<dynamic>? planStream;

  /// Sự kiện `delegation:stream` (tiến trình live của lượt con); mặc định là socket
  final Stream<dynamic>? childStream;

  /// Sự kiện `pm:event` (vòng lặp sự kiện PM); mặc định là socket
  final Stream<dynamic>? eventStream;

  /// Sự kiện kết nối lại socket để đối soát bằng GET
  final Stream<void>? connectEvents;

  /// Máy phụ không hiện nút Đổi điều phối viên.
  final bool isPeerSession;

  /// Model điều phối hiện tại của conversation.
  final String currentModel;

  /// Gọi sau khi máy chủ xác nhận đổi điều phối viên và đã đối soát `GET plan` + `pm-mode`.
  final CoordinatorSwitchedCallback? onCoordinatorSwitched;

  @override
  State<PmPlanMapScreen> createState() => _PmPlanMapScreenState();
}

const double _pmMinScale = 0.05;
const double _pmMaxScale = 2.0;

class _PmPlanMapScreenState extends State<PmPlanMapScreen> {
  late PmPlan _plan = widget.initialPlan;
  late String _currentModel = widget.currentModel;
  List<String> _availableModels = const [];
  List<PmEvent> _events = const [];
  bool _busy = false;
  bool _autoApproveNext = false;
  String _busyLabel = '';
  String _error = '';
  final _hovered = ValueNotifier<({String? taskId, bool goal})?>(null);
  final TransformationController _viewCtrl = TransformationController();
  Size _viewportSize = Size.zero;
  Size _contentSize = Size.zero;
  bool _fitPending = true;
  bool _userInteracted = false;
  StreamSubscription<dynamic>? _planSub;
  StreamSubscription<dynamic>? _childSub;
  StreamSubscription<PmEvent>? _eventSub;
  StreamSubscription<void>? _reconnectSub;

  /// Tiến trình live của các task đang chạy (taskId → đuôi văn bản). Tách khỏi `setState` để sự kiện
  /// stream chỉ dựng lại sheet đang mở, không dựng lại cả sơ đồ.
  final ValueNotifier<Map<String, PmChildStream>> _live = ValueNotifier(
    const {},
  );

  String get _parentConversationId => _plan.parentConversationId.isNotEmpty
      ? _plan.parentConversationId
      : _plan.rootConversationId;

  @override
  void initState() {
    super.initState();
    _autoApproveNext = widget.initialPlan.autoApproved;
    _subscribe();
    _subscribeChild();
    _subscribeEvents();
    unawaited(_refresh());
    unawaited(_loadModels());
  }

  @override
  void didUpdateWidget(covariant PmPlanMapScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.currentModel != widget.currentModel) {
      _currentModel = widget.currentModel;
    }
  }

  Map<String, dynamic>? _asSocketMap(dynamic raw) {
    final value = (raw is List && raw.isNotEmpty) ? raw.first : raw;
    if (value is Map<String, dynamic>) return value;
    if (value is Map) return Map<String, dynamic>.from(value);
    return null;
  }

  void _subscribe() {
    final stream =
        widget.planStream ?? AppDependencies.socket.on('pm:plan:update');
    _planSub = stream.listen((data) {
      if (!mounted) return;
      final map = _asSocketMap(data);
      if (map == null) return;
      final raw = map['plan'];
      if (raw is! Map) return;
      final parsed = PmPlan.fromJson(Map<String, dynamic>.from(raw));
      if (parsed.planId == _plan.planId) {
        setState(() => _plan = parsed);
      }
    });
  }

  void _subscribeChild() {
    final stream =
        widget.childStream ?? AppDependencies.socket.on('delegation:stream');
    _childSub = stream.listen((data) {
      if (!mounted) return;
      final map = _asSocketMap(data);
      if (map == null) return;
      final event = PmChildStream.fromJson(map);
      if (event == null) return;
      // Chỉ nhận tiến trình của đúng kế hoạch này (lọc theo conversation gốc)
      final root = _plan.rootConversationId.isNotEmpty
          ? _plan.rootConversationId
          : _plan.parentConversationId;
      if (root.isNotEmpty &&
          event.rootConversationId.isNotEmpty &&
          event.rootConversationId != root) {
        return;
      }
      final next = Map<String, PmChildStream>.of(_live.value);
      if (event.isRunning) {
        next[event.taskId] = event;
      } else {
        next.remove(event.taskId);
      }
      _live.value = next;
    });
  }

  void _subscribeEvents() {
    _eventSub = widget.repository
        .watchPmEvents(
          parentConversationId: _parentConversationId,
          rawStream: widget.eventStream,
        )
        .listen((event) {
          if (!mounted) return;
          if (event.planId.isNotEmpty && event.planId != _plan.planId) return;
          setState(() {
            _events = mergePmEvents(_events, [event]);
          });
        });
    _reconnectSub = widget.repository
        .watchReconnect(connectEvents: widget.connectEvents)
        .listen((_) {
          if (!mounted) return;
          unawaited(_refresh());
        });
  }

  Future<void> _refresh() async {
    final fresh = await widget.repository.fetchLatestPlan(
      widget.serverAddress,
      planId: _plan.planId,
    );
    if (!mounted) return;
    if (fresh != null) {
      setState(() => _plan = fresh);
    }
    final eventsRes = await widget.repository.fetchEvents(
      widget.serverAddress,
      parentConversationId: _parentConversationId,
    );
    if (!mounted || !eventsRes.ok) return;
    setState(() {
      _events = mergePmEvents(
        _events,
        eventsRes.events.where(
          (e) => e.planId.isEmpty || e.planId == _plan.planId,
        ),
      );
    });
  }

  Future<void> _loadModels() async {
    final models = await widget.repository.fetchAvailableModels(
      widget.serverAddress,
    );
    if (mounted) {
      setState(() => _availableModels = models);
    }
  }

  /// Sự kiện `decision_required` cuối cùng còn hiệu lực, kèm các mục vẫn cần quyết định.
  /// Mục chỉ còn tính khi task tương ứng trong plan vẫn `failed`/`interrupted`/`blocked`
  /// (hoặc không tìm thấy task, để không giấu nhầm); task đã `superseded`/`skipped`/`running`...
  /// thì bỏ. Không còn mục nào thì thẻ ẩn.
  ({PmEvent event, List<PmEventPendingDecision> pending})? _activeDecision() {
    if (!_plan.isActive && _plan.status != 'executing') return null;
    for (var i = _events.length - 1; i >= 0; i--) {
      final e = _events[i];
      if (e.kind == 'plan_closed' ||
          e.kind == 'plan_rejected' ||
          e.kind == 'verify_requested') {
        return null;
      }
      if (e.kind == 'decision_required') {
        final byId = {for (final t in _plan.tasks) t.id: t};
        final remaining = [
          for (final item in e.decisionRequired.pending)
            if (_stillNeedsDecision(item, byId)) item,
        ];
        if (remaining.isEmpty) return null;
        return (event: e, pending: remaining);
      }
    }
    return null;
  }

  static bool _stillNeedsDecision(
    PmEventPendingDecision item,
    Map<String, PmPlanTask> byId,
  ) {
    final task = byId[item.planTaskId];
    if (task == null) {
      // Có planTaskId nhưng plan không còn task đó: coi như đã xử lý
      return item.planTaskId.isEmpty;
    }
    return task.status == 'failed' ||
        task.status == 'interrupted' ||
        task.status == 'blocked';
  }

  void _openEventLog() {
    unawaited(
      showPmEventLogSheet(
        context,
        serverAddress: widget.serverAddress,
        parentConversationId: _parentConversationId,
        planId: _plan.planId,
        repository: widget.repository,
        eventStream: widget.eventStream,
        connectEvents: widget.connectEvents,
        initialEvents: _events,
      ),
    );
  }

  void _openSwitchCoordinator() {
    if (_busy || !_plan.isActive || widget.isPeerSession) return;
    unawaited(
      showCoordinatorSwitchSheet(
        context,
        serverAddress: widget.serverAddress,
        conversationId: _parentConversationId,
        currentModel: _currentModel,
        repository: widget.repository,
        onSwitched: (model, freshPlan, freshPmMode) {
          if (!mounted) return;
          setState(() {
            _currentModel = model;
            if (freshPlan != null) _plan = freshPlan;
            _error = '';
          });
          widget.onCoordinatorSwitched?.call(model, freshPlan, freshPmMode);
          unawaited(_refresh());
        },
        onReconciled: (freshPlan, _) {
          if (!mounted) return;
          if (freshPlan != null) {
            setState(() => _plan = freshPlan);
          }
          unawaited(_refresh());
        },
      ),
    );
  }

  void _fitToViewport() {
    if (_viewportSize.isEmpty || _contentSize.isEmpty) return;
    const margin = 24.0;
    final availW = math.max(1.0, _viewportSize.width - margin * 2);
    final availH = math.max(1.0, _viewportSize.height - margin * 2);
    final scale = math
        .min(availW / _contentSize.width, availH / _contentSize.height)
        .clamp(_pmMinScale, 1.0)
        .toDouble();
    final dx = (_viewportSize.width - _contentSize.width * scale) / 2;
    final dy = (_viewportSize.height - _contentSize.height * scale) / 2;
    _viewCtrl.value = Matrix4.identity()
      ..translateByDouble(dx, dy, 0, 1)
      // Đồng bộ cả trục Z vì InteractiveViewer dùng getMaxScaleOnAxis() để clamp zoom
      ..scaleByDouble(scale, scale, scale, 1);
    _userInteracted = false;
  }

  @override
  void dispose() {
    _planSub?.cancel();
    _childSub?.cancel();
    _eventSub?.cancel();
    _reconnectSub?.cancel();
    _live.dispose();
    _hovered.dispose();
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

  Future<String?> _overrideModel(PmPlanTask task, String newModel) async {
    if (_busy || newModel == task.assignedModel) return null;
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
    if (!mounted) return res.error;
    final fresh = await widget.repository.fetchLatestPlan(
      widget.serverAddress,
      planId: _plan.planId,
    );
    if (!mounted) return res.error;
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
    return res.error;
  }

  void _openTaskDetail(PmPlanTask task) {
    final initialLive = task.taskId.isEmpty ? null : _live.value[task.taskId];
    unawaited(
      showSubagentDetailSheet(
        context,
        source: SubagentDetailSource.pmTask(
          plan: _plan,
          task: task,
          initialLive: initialLive,
        ),
        serverAddress: widget.serverAddress,
        repository: SubagentRepository(delegationRepository: widget.repository),
        childStream: widget.childStream,
        planStream: widget.planStream,
        connectEvents: widget.connectEvents,
        canEditModel: _plan.isPendingApproval && !_busy,
        availableModels: _availableModels,
        onChangeModel: (m) => _overrideModel(task, m),
        onCancelled: () => unawaited(_refresh()),
      ),
    );
  }

  Widget _mapCard({
    required Rect rect,
    required Widget child,
    String? taskId,
    bool goal = false,
  }) {
    final target = (taskId: taskId, goal: goal);
    return Positioned.fromRect(
      key: ValueKey(target),
      rect: rect,
      child: MouseRegion(
        onEnter: (_) => _hovered.value = target,
        onExit: (_) {
          if (_hovered.value == target) _hovered.value = null;
        },
        child: child,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = reduceMotionOf(context);
    final animDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 220);
    final decision = _activeDecision();

    final layout = PmPlanLayout(_plan, _events);
    final verifyColor = switch (_plan.status) {
      'completed' => context.status.success,
      'verifying' => scheme.primary,
      'needs_fix' => context.status.warning,
      'unresolved' || 'failed' => scheme.error,
      'cancelled' || 'rejected' => scheme.outline,
      _ => context.status.success,
    };
    final verifyStatusLabel = switch (_plan.status) {
      'completed' => 'Đạt',
      'verifying' =>
        _plan.verifyRound > 0
            ? 'Đang kiểm chứng (vòng ${_plan.verifyRound})'
            : 'Đang kiểm chứng',
      'needs_fix' => 'Cần sửa',
      'unresolved' => 'Chưa giải quyết',
      'failed' => 'Có lỗi',
      'rejected' => 'Đã từ chối',
      'cancelled' => 'Đã hủy',
      _ => 'Chờ các task',
    };

    return GlassScreenScaffold(
      titleSpacing: 0,
      titleWidget: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text(
            'Sơ đồ phân rã PM',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontWeight: FontWeight.w700, fontSize: 17),
          ),
          Text(
            '${_plan.tasks.length} việc con · ${_plan.statusLabel}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
          ),
        ],
      ),
      actions: [
        if (_plan.isActive && !widget.isPeerSession)
          IconButton(
            key: const Key('pm-plan-map-switch-coordinator'),
            tooltip: 'Đổi điều phối viên',
            onPressed: _busy ? null : _openSwitchCoordinator,
            icon: const Icon(Icons.switch_account_rounded, size: 20),
          ),
        IconButton(
          key: const Key('pm-plan-map-event-log'),
          tooltip: 'Nhật ký sự kiện',
          onPressed: _openEventLog,
          icon: const Icon(Icons.history_rounded, size: 20),
        ),
        IconButton(
          tooltip: 'Làm mới từ máy chủ',
          onPressed: _refresh,
          icon: const Icon(Icons.refresh_rounded, size: 20),
        ),
        IconButton(
          key: const Key('pm-plan-map-fit'),
          tooltip: 'Vừa màn hình',
          onPressed: _fitToViewport,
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
          // Giảm chuyển động: đổi ngay, không dùng AnimatedSize/AnimatedSwitcher
          // (AnimatedSize với Duration.zero tự làm bẩn layout của chính nó).
          if (reduceMotion)
            decision == null
                ? const SizedBox.shrink(key: ValueKey('pm-decision-empty'))
                : _DecisionRequiredCard(
                    key: ValueKey('pm-decision-${decision.event.seq}'),
                    event: decision.event,
                    pending: decision.pending,
                    busy: _busy,
                    busyLabel: _busyLabel,
                    onCancelPlan: _reject,
                  )
          else
            AnimatedSize(
              duration: animDuration,
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: AnimatedSwitcher(
                duration: animDuration,
                child: decision == null
                    ? const SizedBox.shrink(key: ValueKey('pm-decision-empty'))
                    : _DecisionRequiredCard(
                        key: ValueKey('pm-decision-${decision.event.seq}'),
                        event: decision.event,
                        pending: decision.pending,
                        busy: _busy,
                        busyLabel: _busyLabel,
                        onCancelPlan: _reject,
                      ),
              ),
            ),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                _viewportSize = constraints.biggest;
                final content = layout.size;
                final contentChanged = content != _contentSize;
                _contentSize = content;
                if (_fitPending || (contentChanged && !_userInteracted)) {
                  _fitPending = false;
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) _fitToViewport();
                  });
                }
                return InteractiveViewer(
                  key: const Key('pm-plan-map-viewer'),
                  transformationController: _viewCtrl,
                  onInteractionStart: (_) => _userInteracted = true,
                  constrained: false,
                  boundaryMargin: const EdgeInsets.all(double.infinity),
                  minScale: _pmMinScale,
                  maxScale: _pmMaxScale,
                  child: SizedBox(
                    width: layout.size.width,
                    height: layout.size.height,
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: RepaintBoundary(
                            child: ValueListenableBuilder(
                              valueListenable: _hovered,
                              builder: (context, target, _) => CustomPaint(
                                painter: PmPlanEdgePainter(
                                  edges: layout.edges,
                                  color: scheme.onSurfaceVariant,
                                  replacementColor: scheme.tertiary,
                                  background: scheme.surface,
                                  highlight: scheme.primary,
                                  highlighted: target == null
                                      ? const {}
                                      : layout.pathTo(
                                          target.taskId,
                                          goal: target.goal,
                                        ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        // Root node: Mục tiêu chính
                        _mapCard(
                          goal: true,
                          rect: layout.goal,
                          child: _StaticMapCard(
                            badge: 'MỤC TIÊU CHÍNH',
                            badgeColor: scheme.primary,
                            title: _plan.goal,
                            subtitle:
                                '${_plan.tasks.length} task · ${layout.waveCount} wave',
                            icon: Icons.flag_rounded,
                            statusLabel: _plan.statusLabel,
                          ),
                        ),
                        // Task nodes theo wave
                        for (final task in _plan.tasks)
                          _mapCard(
                            taskId: task.id,
                            rect: layout.nodes[task.id]!,
                            child: _TaskNodeCard(
                              task: task,
                              planStatus: _plan.status,
                              onTap: () => _openTaskDetail(task),
                            ),
                          ),
                        // Verify node cuối
                        _mapCard(
                          rect: layout.verify,
                          child: _StaticMapCard(
                            badge: 'KIỂM CHỨNG PM',
                            badgeColor: verifyColor,
                            title: _plan.verificationSteps.isEmpty
                                ? 'Review diff & kiểm tra kết quả'
                                : _plan.verificationSteps.first,
                            subtitle: _plan.verificationSteps.length > 1
                                ? '+${_plan.verificationSteps.length - 1} bước kiểm chứng khác'
                                : 'Tự động gọi lại PM khi xong',
                            icon: Icons.verified_rounded,
                            statusLabel: verifyStatusLabel,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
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
                child: _busy
                    ? Row(
                        children: [
                          const SizedBox(
                            width: 16,
                            height: 16,
                            child: ThrottledSpinner(strokeWidth: 2),
                          ),
                          const SizedBox(width: 8),
                          Expanded(child: Text(_busyLabel)),
                        ],
                      )
                    : Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 12,
                        runSpacing: 6,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Checkbox(
                                value: _autoApproveNext,
                                onChanged: (v) => setState(
                                  () => _autoApproveNext = v ?? false,
                                ),
                              ),
                              Flexible(
                                child: Text(
                                  'Tự duyệt các kế hoạch sau',
                                  style: textTheme.bodySmall,
                                ),
                              ),
                            ],
                          ),
                          Wrap(
                            alignment: WrapAlignment.end,
                            spacing: 10,
                            runSpacing: 6,
                            children: [
                              OutlinedButton(
                                key: const Key('pm-plan-map-reject'),
                                onPressed: _reject,
                                child: const Text('Từ chối'),
                              ),
                              FilledButton.icon(
                                key: const Key('pm-plan-map-approve'),
                                onPressed: _approve,
                                icon: const Icon(
                                  Icons.play_arrow_rounded,
                                  size: 18,
                                ),
                                label: const Text('Duyệt & Chạy'),
                              ),
                            ],
                          ),
                        ],
                      ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Thẻ **Cần quyết định** (gọn): mặc định một hàng ~48 px gồm tóm tắt, đồng hồ đếm ngược bằng
/// [ThrottledTicker] và nút Hủy plan. Bấm vào hàng thì mở rộng tại chỗ để xem lời giải thích và
/// danh sách lỗi. Chỉ để người dùng theo dõi (model chính là bên quyết định).
class _DecisionRequiredCard extends StatefulWidget {
  const _DecisionRequiredCard({
    super.key,
    required this.event,
    required this.pending,
    required this.busy,
    required this.busyLabel,
    required this.onCancelPlan,
  });

  final PmEvent event;

  /// Các mục còn cần quyết định (đã lọc theo trạng thái task hiện tại).
  final List<PmEventPendingDecision> pending;
  final bool busy;
  final String busyLabel;
  final VoidCallback onCancelPlan;

  @override
  State<_DecisionRequiredCard> createState() => _DecisionRequiredCardState();
}

class _DecisionRequiredCardState extends State<_DecisionRequiredCard> {
  bool _expanded = false;

  static String _idOf(PmEventPendingDecision item) =>
      item.planTaskId.isNotEmpty ? item.planTaskId : item.taskId;

  String _summary() {
    final items = widget.pending;
    if (items.length == 1) {
      final item = items.first;
      final id = _idOf(item);
      final kind = pmFailureKindLabel(item.failureKind);
      return id.isEmpty ? kind : '$id $kind';
    }
    return '${items.length} task cần quyết định';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final textTheme = Theme.of(context).textTheme;
    final deadline = widget.event.decisionRequired.deadlineTime;
    final reduceMotion = reduceMotionOf(context);
    final dur = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 200);
    final maxListHeight = MediaQuery.sizeOf(context).height * 0.35;
    final busy = widget.busy;

    final headline = busy && widget.busyLabel.isNotEmpty
        ? widget.busyLabel
        : 'Cần quyết định · ${_summary()}';

    final Widget details = !_expanded
        ? const SizedBox(width: double.infinity)
        : ConstrainedBox(
            key: const Key('pm-decision-details'),
            constraints: BoxConstraints(maxHeight: maxListHeight),
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Model chính đang quyết định; bạn chỉ xem — có thể hủy plan nếu cần.',
                    style: textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 6),
                  for (final item in widget.pending)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            Icons.error_outline_rounded,
                            size: 14,
                            color: scheme.error,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              [
                                if (_idOf(item).isNotEmpty) _idOf(item),
                                pmFailureKindLabel(item.failureKind),
                                if (item.error.trim().isNotEmpty)
                                  item.error.trim(),
                              ].join(' · '),
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: textTheme.bodySmall?.copyWith(
                                color: scheme.onSurface,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          );

    return Container(
      key: const Key('pm-decision-card'),
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      decoration: BoxDecoration(
        color: status.warning.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: status.warning.withValues(alpha: 0.55),
          width: 1.1,
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: 44,
            child: LayoutBuilder(
              builder: (context, c) {
                final wide = c.maxWidth >= 520;
                final cancelIcon = busy
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: ThrottledSpinner(strokeWidth: 2),
                      )
                    : Icon(
                        Icons.stop_circle_outlined,
                        size: 18,
                        color: scheme.error,
                      );
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: InkWell(
                        key: const Key('pm-decision-toggle'),
                        borderRadius: const BorderRadius.horizontal(
                          left: Radius.circular(12),
                        ),
                        onTap: () => setState(() => _expanded = !_expanded),
                        child: Padding(
                          padding: const EdgeInsets.only(left: 10, right: 4),
                          child: Row(
                            children: [
                              Icon(
                                Icons.gavel_rounded,
                                size: 18,
                                color: status.warning,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  headline,
                                  key: const Key('pm-decision-summary'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: textTheme.labelLarge?.copyWith(
                                    fontWeight: FontWeight.w700,
                                    color: scheme.onSurface,
                                  ),
                                ),
                              ),
                              if (deadline != null && !busy) ...[
                                const SizedBox(width: 6),
                                ConstrainedBox(
                                  constraints: const BoxConstraints(
                                    maxWidth: 140,
                                  ),
                                  child: _DecisionDeadlineCountdown(
                                    key: const Key('pm-decision-countdown'),
                                    deadlineAt: deadline,
                                  ),
                                ),
                              ],
                              AnimatedRotation(
                                turns: _expanded ? 0.5 : 0,
                                duration: dur,
                                child: Icon(
                                  Icons.expand_more_rounded,
                                  size: 20,
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    if (wide)
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: TextButton.icon(
                          key: const Key('pm-decision-cancel-plan'),
                          onPressed: busy ? null : widget.onCancelPlan,
                          icon: cancelIcon,
                          label: const Text(
                            'Hủy plan',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            softWrap: false,
                          ),
                          style: TextButton.styleFrom(
                            foregroundColor: scheme.error,
                            visualDensity: VisualDensity.compact,
                          ),
                        ),
                      )
                    else
                      IconButton(
                        key: const Key('pm-decision-cancel-plan'),
                        tooltip: 'Hủy plan',
                        onPressed: busy ? null : widget.onCancelPlan,
                        icon: cancelIcon,
                        visualDensity: VisualDensity.compact,
                        constraints: const BoxConstraints(
                          minWidth: 36,
                          minHeight: 36,
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
          if (reduceMotion)
            details
          else
            AnimatedSize(
              duration: dur,
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: details,
            ),
        ],
      ),
    );
  }
}

class _DecisionDeadlineCountdown extends StatefulWidget {
  const _DecisionDeadlineCountdown({super.key, required this.deadlineAt});

  final DateTime deadlineAt;

  @override
  State<_DecisionDeadlineCountdown> createState() =>
      _DecisionDeadlineCountdownState();
}

class _DecisionDeadlineCountdownState
    extends State<_DecisionDeadlineCountdown> {
  final ThrottledTicker _ticker = ThrottledTicker();
  final ValueNotifier<int> _secondsLeft = ValueNotifier<int>(0);
  bool _tickerOn = true;

  @override
  void initState() {
    super.initState();
    _ticker.phase.addListener(_refreshSeconds);
    _refreshSeconds();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _tickerOn = tickerEnabledOf(context);
    _sync();
  }

  @override
  void didUpdateWidget(covariant _DecisionDeadlineCountdown oldWidget) {
    super.didUpdateWidget(oldWidget);
    _refreshSeconds();
    _sync();
  }

  void _sync() {
    // Period lớn để mỗi nhịp 1 giây đều đổi phase và báo listener.
    _ticker.period = const Duration(hours: 1);
    if (_tickerOn && _secondsLeft.value > 0) {
      _ticker.start(interval: const Duration(seconds: 1));
    } else {
      _ticker.stop();
    }
  }

  void _refreshSeconds() {
    final secs = math.max(
      0,
      widget.deadlineAt.difference(DateTime.now()).inSeconds,
    );
    if (secs != _secondsLeft.value) {
      _secondsLeft.value = secs;
    }
    if (secs <= 0 && _ticker.isRunning) {
      _ticker.stop();
    }
  }

  @override
  void dispose() {
    _ticker.phase.removeListener(_refreshSeconds);
    _ticker.dispose();
    _secondsLeft.dispose();
    super.dispose();
  }

  String _format(int secs) {
    if (secs <= 0) return 'Đã hết thời gian chờ';
    final mins = secs ~/ 60;
    final rem = secs % 60;
    return 'Còn ${mins.toString().padLeft(2, '0')}:${rem.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final status = context.status;
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    return ValueListenableBuilder<int>(
      valueListenable: _secondsLeft,
      builder: (_, secs, _) {
        final expired = secs <= 0;
        final color = expired ? scheme.error : status.warning;
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.16),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            _format(secs),
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.ellipsis,
            style: textTheme.labelSmall?.copyWith(
              fontWeight: FontWeight.w700,
              color: color,
            ),
          ),
        );
      },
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
  const _TaskNodeCard({
    required this.task,
    required this.planStatus,
    required this.onTap,
  });

  final String planStatus;

  final PmPlanTask task;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final statusStyle = switch (task.status) {
      'completed' => (
        color: context.status.success,
        icon: Icons.check_circle_rounded,
      ),
      'running' => (color: scheme.primary, icon: Icons.circle),
      'failed' ||
      'interrupted' => (color: scheme.error, icon: Icons.error_rounded),
      'blocked' => (color: context.status.warning, icon: Icons.block_rounded),
      'superseded' => (color: scheme.tertiary, icon: Icons.autorenew_rounded),
      'skipped' => (color: scheme.outline, icon: Icons.skip_next_rounded),
      'cancelled' => (color: scheme.outline, icon: Icons.stop_circle_outlined),
      _ => (color: context.status.warning, icon: Icons.circle),
    };
    final dotColor = statusStyle.color;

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
                    Icon(statusStyle.icon, size: 12, color: dotColor),
                  const SizedBox(width: 4),
                  Builder(
                    builder: (context) {
                      final label = Text(
                        pmTaskStatusLabel(task.status, planStatus: planStatus),
                        key: ValueKey('pm-plan-node-status-${task.id}'),
                        style: textTheme.labelSmall?.copyWith(
                          color: dotColor,
                          fontWeight: FontWeight.w600,
                        ),
                      );
                      // Giảm chuyển động: đổi nhãn ngay (AnimatedSize Duration.zero gây lỗi layout)
                      if (reduceMotionOf(context)) return label;
                      return AnimatedSize(
                        duration: const Duration(milliseconds: 160),
                        child: label,
                      );
                    },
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
                    child: Builder(
                      builder: (_) {
                        final info = parseSubagentModelInfo(
                          rawModel: task.assignedModel,
                        );
                        final rank = task.priorityRank != null
                            ? '#${task.priorityRank} '
                            : '';
                        final effort = info.hasEffort
                            ? ' · ${info.effortKey}'
                            : '';
                        return Text(
                          '$rank${task.providerLabel} · ${info.hasModel ? info.displayModel : task.shortModelName}$effort',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.labelSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        );
                      },
                    ),
                  ),
                  if (task.retriesUsed > 0)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: context.status.warning.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        'Thử lại: ${task.retriesUsed}',
                        style: textTheme.labelSmall?.copyWith(
                          color: context.status.warning,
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
