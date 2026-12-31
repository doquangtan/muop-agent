import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/ai_brand.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/ai_brand_icon.dart';
import 'package:muop_agent/core/widgets/throttled_linear_progress.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/chat/domain/chat_entities.dart';
import 'package:muop_agent/features/chat/domain/turn_actions.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/account_model.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/server_files/presentation/server_file_browser_sheet.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/subagents/data/subagent_repository.dart';
import 'package:muop_agent/features/subagents/domain/subagent_detail_models.dart';
import 'package:muop_agent/features/subagents/domain/subagent_model_parser.dart';
import 'package:muop_agent/features/subagents/presentation/agent_step_detail_sheet.dart';
import 'package:muop_agent/features/subagents/presentation/subagent_actions_tab.dart';
import 'package:muop_agent/features/subagents/presentation/subagent_files_tab.dart';
import 'package:muop_agent/features/subagents/presentation/subagent_prompt_tab.dart';

enum _DetailTab { actions, files, prompt }

/// Widget chi tiết sub-agent **dùng chung duy nhất** cho tất cả màn hình:
/// `TaskPanel`, `AgentMapScreen`, `PmPlanMapScreen`, và `PmPlanBannerCard`.
///
/// Tự cập nhật realtime theo room `conversation:{rootId}` (`delegation:stream`, `pm:plan:update`,
/// `conversation:update`, `conversation:stream`) và đối soát qua `GET /api/subagent/detail`
/// khi mở, khi nối lại socket và sau mọi thao tác.
class SubagentDetailView extends StatefulWidget {
  const SubagentDetailView({
    super.key,
    required this.source,
    required this.serverAddress,
    this.repository = const SubagentRepository(),
    this.scrollController,
    this.onClose,
    this.onInspectFileChange,
    this.onDownloadFile,
    this.canEditModel = false,
    this.availableModels = const [],
    this.accountLabels = const {},
    this.onChangeModel,
    this.onCancelTask,
    this.onCancelled,
    this.onStopTurn,
    this.childStream,
    this.chatStream,
    this.planStream,
    this.sessionUpdateStream,
    this.connectEvents,
  });

  final SubagentDetailSource source;
  final String serverAddress;
  final SubagentRepository repository;
  final ScrollController? scrollController;
  final VoidCallback? onClose;
  final void Function(String filePath, GroupedFileChange? change)?
  onInspectFileChange;
  final ValueChanged<String>? onDownloadFile;

  /// Cho phép đổi model trực tiếp (dùng trong PM Mode khi kế hoạch đang chờ duyệt).
  final bool canEditModel;
  final List<String> availableModels;

  /// Tên hiển thị của tài khoản sandbox theo id (`sb-1` → `Dev`); thiếu thì tự tải từ `/api/meta`.
  final Map<String, String> accountLabels;

  /// Callback tùy chọn khi đổi model; nếu null và có `pmContext` thì widget tự gọi API và đối soát GET.
  final Future<String?> Function(String newModel)? onChangeModel;

  /// Callback tùy chọn khi hủy task; nếu null thì widget tự gọi `POST /api/delegation/cancel` và đối soát GET.
  final Future<String?> Function(String taskId)? onCancelTask;
  final VoidCallback? onCancelled;

  /// Callback dừng lượt đang chạy khi hiển thị Coordinator (`isRoot == true`).
  final VoidCallback? onStopTurn;

  // Các stream tùy chọn để inject trong widget test
  final Stream<dynamic>? childStream;
  final Stream<dynamic>? chatStream;
  final Stream<dynamic>? planStream;
  final Stream<dynamic>? sessionUpdateStream;
  final Stream<void>? connectEvents;

  @override
  State<SubagentDetailView> createState() => _SubagentDetailViewState();
}

class _SubagentDetailViewState extends State<SubagentDetailView> {
  late SubagentDetail _detail;
  late _DetailTab _activeTab;

  bool _refreshing = false;
  bool _cancelling = false;
  bool _stoppingTurn = false;
  bool _changingModel = false;
  String _actionError = '';
  bool _liveExpanded = false;
  bool _thinkingExpanded = false;
  bool _summaryExpanded = false;
  Timer? _stopTurnTimeout;

  final ThrottledTicker _clockTicker = ThrottledTicker();
  final ValueNotifier<DateTime> _now = ValueNotifier<DateTime>(DateTime.now());
  bool _tickerOn = true;

  StreamSubscription<PmChildStream>? _childSub;
  StreamSubscription<ChatTurnStreamState>? _chatSub;
  StreamSubscription<PmPlan>? _planSub;
  StreamSubscription<String>? _sessionSub;
  StreamSubscription<void>? _reconnectSub;

  @override
  void initState() {
    super.initState();
    _detail = widget.source.initial;
    _activeTab = _detail.isPlanned ? _DetailTab.prompt : _DetailTab.actions;
    _clockTicker.phase.addListener(_onClockTick);
    _subscribe();
    unawaited(_reconcile());
    unawaited(_loadAccountLabels());
  }

  /// Nhãn tài khoản sandbox (chip CLI `Main` hoặc tên tài khoản): tải một lần, lỗi thì chip dùng nhãn mặc định `Sandbox`.
  Map<String, String> _fetchedAccountLabels = const {};

  Future<void> _loadAccountLabels() async {
    if (widget.accountLabels.isNotEmpty || widget.serverAddress.isEmpty) return;
    try {
      final meta = await const DelegationRepository().fetchModelMeta(
        widget.serverAddress,
      );
      if (!mounted || meta.accountLabels.isEmpty) return;
      setState(() => _fetchedAccountLabels = meta.accountLabels);
    } catch (_) {}
  }

  /// Chip CLI: `Main` (tài khoản chính) hoặc tên tài khoản sandbox của model task.
  String _accountChipLabel(SubagentModelInfo info) {
    final id = info.accountId;
    if (id == null) return 'Main';
    return accountDisplayLabel(id, {
      ..._fetchedAccountLabels,
      ...widget.accountLabels,
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _tickerOn = tickerEnabledOf(context);
    _syncClock();
  }

  void _onClockTick() {
    if (!mounted) return;
    _now.value = DateTime.now();
  }

  void _syncClock() {
    _clockTicker.period = const Duration(hours: 1);
    if (_tickerOn && _detail.isRunning) {
      _clockTicker.start(interval: const Duration(seconds: 1));
    } else {
      _clockTicker.stop();
    }
  }

  void _subscribe() {
    if (_detail.isRoot) {
      _chatSub = widget.repository
          .watchChatStream(rawStream: widget.chatStream)
          .listen(_handleChatStream);
    } else {
      _childSub = widget.repository
          .watchChildStream(rawStream: widget.childStream)
          .listen(_handleChildStream);
      _planSub = widget.repository
          .watchPlanUpdate(rawStream: widget.planStream)
          .listen(_handlePlanUpdate);
    }
    _sessionSub = widget.repository
        .watchSessionUpdateIds(rawStream: widget.sessionUpdateStream)
        .listen(_handleSessionUpdate);
    _reconnectSub = widget.repository
        .watchReconnect(connectEvents: widget.connectEvents)
        .listen((_) {
          if (mounted) unawaited(_reconcile());
        });
  }

  void _handleChatStream(ChatTurnStreamState event) {
    if (!mounted || !_detail.isRoot) return;
    final targetId = _detail.rootConversationId.isNotEmpty
        ? _detail.rootConversationId
        : _detail.id;
    if (targetId.isNotEmpty &&
        event.conversationId.isNotEmpty &&
        event.conversationId != targetId) {
      return;
    }

    final session = widget.source.sessionReader?.call();
    setState(() {
      if (event.isRunning) {
        final actionHeadline = switch (event.activeStepType) {
          'thinking' => 'Đang suy luận…',
          'background_wait' => 'Đang chờ tác vụ nền…',
          'tool' || 'tool_call' => 'Đang gọi công cụ…',
          _ =>
            _detail.currentActionText.isNotEmpty
                ? _detail.currentActionText
                : 'Đang phản hồi…',
        };
        _detail = _detail.copyWith(
          status: AgentStatus.running,
          provider: event.provider.isNotEmpty
              ? event.provider
              : _detail.provider,
          assignedModel: event.model.isNotEmpty
              ? event.model
              : _detail.assignedModel,
          executedModel: event.model.isNotEmpty
              ? event.model
              : _detail.executedModel,
          prompt: event.userPrompt.trim().isNotEmpty
              ? event.userPrompt.trim()
              : _detail.prompt,
          currentActionText: actionHeadline,
          startedAt: _detail.startedAt ?? event.startedAt,
          live: SubagentLiveState.fromChatStream(event),
          updatedAt: DateTime.now(),
        );
      } else {
        _stoppingTurn = false;
        _stopTurnTimeout?.cancel();
        _stopTurnTimeout = null;
        final err = event.error.trim();
        _detail = _detail.copyWith(
          status: err.isNotEmpty
              ? AgentStatus.error
              : (session?.status == AgentStatus.error
                    ? AgentStatus.error
                    : AgentStatus.completed),
          clearLive: true,
          error: err.isNotEmpty ? err : _detail.error,
          steps: session?.steps ?? _detail.steps,
          totalSteps: session != null
              ? session.steps.length
              : _detail.totalSteps,
          filesTouched: session?.filesTouched ?? _detail.filesTouched,
          totalInputTokens:
              session?.totalInputTokens ?? _detail.totalInputTokens,
          totalOutputTokens:
              session?.totalOutputTokens ?? _detail.totalOutputTokens,
          totalCacheTokens:
              session?.totalCacheTokens ?? _detail.totalCacheTokens,
          contextTokens: session?.contextTokens ?? _detail.contextTokens,
          finishedAt: DateTime.now(),
          updatedAt: DateTime.now(),
        );
      }
    });
    _syncClock();
  }

  bool _matchesChildStream(PmChildStream event) {
    if (_detail.rootConversationId.isNotEmpty &&
        event.rootConversationId.isNotEmpty &&
        event.rootConversationId != _detail.rootConversationId) {
      return false;
    }
    if (_detail.taskId.isNotEmpty && event.taskId == _detail.taskId) {
      return true;
    }
    if (_detail.childConversationId.isNotEmpty &&
        event.conversationId == _detail.childConversationId) {
      return true;
    }
    if (_detail.id.isNotEmpty && event.conversationId == _detail.id) {
      return true;
    }
    return false;
  }

  void _handleChildStream(PmChildStream event) {
    if (!mounted || !_matchesChildStream(event)) return;
    final wasRunning = _detail.isRunning;
    setState(() {
      if (event.isRunning) {
        _detail = _detail.copyWith(
          status: AgentStatus.running,
          live: SubagentLiveState.fromPmChildStream(event),
          updatedAt: DateTime.now(),
        );
      } else {
        _detail = _detail.copyWith(clearLive: true, updatedAt: DateTime.now());
      }
    });
    _syncClock();
    // Khi worker vừa kết thúc stream → đối soát GET để lấy trạng thái cuối, token, diff và summary thật
    if (wasRunning && !event.isRunning) {
      unawaited(_reconcile());
    }
  }

  void _handlePlanUpdate(PmPlan plan) {
    if (!mounted) return;
    final targetPlanId = widget.source.planId.isNotEmpty
        ? widget.source.planId
        : (_detail.pmContext?.planId ?? '');
    if (targetPlanId.isEmpty || plan.planId != targetPlanId) return;
    final targetPlanTaskId = widget.source.planTaskId.isNotEmpty
        ? widget.source.planTaskId
        : (_detail.pmContext?.planTaskId ?? '');
    final matching = plan.tasks.where(
      (t) =>
          (targetPlanTaskId.isNotEmpty && t.id == targetPlanTaskId) ||
          (_detail.taskId.isNotEmpty && t.taskId == _detail.taskId),
    );
    if (matching.isEmpty) return;
    final task = matching.first;
    setState(() {
      _detail = _detail.copyWith(
        status: AgentStatus.fromName(task.status),
        taskId: task.taskId.isNotEmpty ? task.taskId : _detail.taskId,
        childConversationId: task.childConversationId.isNotEmpty
            ? task.childConversationId
            : _detail.childConversationId,
        assignedModel: task.assignedModel.isNotEmpty
            ? task.assignedModel
            : _detail.assignedModel,
        summary: task.summary.isNotEmpty ? task.summary : _detail.summary,
        error: task.error.isNotEmpty ? task.error : _detail.error,
        pmContext: SubagentPmContext.fromPmPlanTask(plan, task),
      );
    });
    _syncClock();
    unawaited(_reconcile());
  }

  void _handleSessionUpdate(String sessionId) {
    if (!mounted) return;
    final rootId = _detail.rootConversationId.isNotEmpty
        ? _detail.rootConversationId
        : widget.source.parentConversationId;
    final matchesSession =
        (rootId.isNotEmpty && sessionId == rootId) ||
        (_detail.isRoot && _detail.id.isNotEmpty && sessionId == _detail.id) ||
        (_detail.parentId.isNotEmpty && sessionId == _detail.parentId) ||
        (_detail.childConversationId.isNotEmpty &&
            sessionId == _detail.childConversationId);
    if (!matchesSession) return;

    // Coordinator (isRoot): cập nhật trực tiếp từ session mới nhất (steps, tokens, files, model)
    if (_detail.isRoot) {
      final session = widget.source.sessionReader?.call();
      if (session == null) return;
      final latestModel = session.contextModel.trim().isNotEmpty
          ? session.contextModel.trim()
          : session.selectedModel.trim();
      final stillRunning =
          (_detail.live?.isRunning == true) ||
          session.status == AgentStatus.running;
      setState(() {
        if (!stillRunning) {
          _stoppingTurn = false;
          _stopTurnTimeout?.cancel();
          _stopTurnTimeout = null;
        }
        _detail = _detail.copyWith(
          status: stillRunning ? AgentStatus.running : session.status,
          provider: session.source.isNotEmpty
              ? session.source
              : _detail.provider,
          assignedModel: latestModel.isNotEmpty
              ? latestModel
              : _detail.assignedModel,
          steps: session.steps,
          totalSteps: session.steps.length,
          filesTouched: session.filesTouched,
          totalInputTokens: session.totalInputTokens,
          totalOutputTokens: session.totalOutputTokens,
          totalCacheTokens: session.totalCacheTokens,
          contextTokens: session.contextTokens,
          currentActionText:
              session.steps.isNotEmpty &&
                  session.steps.last.vietnameseTitle.isNotEmpty
              ? session.steps.last.vietnameseTitle
              : _detail.currentActionText,
          updatedAt: session.updatedAt,
          finishedAt: stillRunning ? _detail.finishedAt : session.updatedAt,
        );
      });
      _syncClock();
      return;
    }

    // Cập nhật nhanh từ sessionReader nếu có, sau đó đối soát GET để lấy đầy đủ steps/files/tokens
    final session = widget.source.sessionReader?.call();
    if (session != null) {
      final matching = session.subagentLanes.where(
        (l) =>
            l.id == _detail.id ||
            (_detail.taskId.isNotEmpty && l.taskId == _detail.taskId) ||
            (_detail.childConversationId.isNotEmpty &&
                l.childConversationId == _detail.childConversationId),
      );
      if (matching.isNotEmpty) {
        final lane = matching.first;
        setState(() {
          _detail = _detail.copyWith(
            status: lane.status,
            currentActionText: lane.currentActionText.isNotEmpty
                ? lane.currentActionText
                : _detail.currentActionText,
            currentToolName: lane.currentToolName.isNotEmpty
                ? lane.currentToolName
                : _detail.currentToolName,
            totalInputTokens: lane.totalInputTokens > 0
                ? lane.totalInputTokens
                : _detail.totalInputTokens,
            totalOutputTokens: lane.totalOutputTokens > 0
                ? lane.totalOutputTokens
                : _detail.totalOutputTokens,
            totalCacheTokens: lane.totalCacheTokens > 0
                ? lane.totalCacheTokens
                : _detail.totalCacheTokens,
            contextTokens: lane.contextTokens > 0
                ? lane.contextTokens
                : _detail.contextTokens,
            totalSteps: lane.totalSteps > 0
                ? lane.totalSteps
                : _detail.totalSteps,
            updatedAt: lane.lastUpdated ?? _detail.updatedAt,
          );
        });
        _syncClock();
      }
    }
    unawaited(_reconcile());
  }

  Future<void> _reconcile() async {
    if (_refreshing || _detail.isRoot) return;
    final addr = widget.serverAddress.trim();
    if (addr.isEmpty) return;

    final planId = widget.source.planId.isNotEmpty
        ? widget.source.planId
        : (_detail.pmContext?.planId ?? '');
    final planTaskId = widget.source.planTaskId.isNotEmpty
        ? widget.source.planTaskId
        : (_detail.pmContext?.planTaskId ?? '');
    final parentId = widget.source.parentConversationId.isNotEmpty
        ? widget.source.parentConversationId
        : (_detail.rootConversationId.isNotEmpty
              ? _detail.rootConversationId
              : _detail.parentId);

    setState(() => _refreshing = true);
    final res = await widget.repository.fetchDetail(
      addr,
      taskId: _detail.taskId,
      childId: _detail.childConversationId,
      parentId: parentId,
      laneId: _detail.id,
      planId: planId,
      planTaskId: planTaskId,
    );
    if (!mounted) return;
    setState(() {
      _refreshing = false;
      if (res.ok && res.detail != null) {
        final fetched = res.detail!;
        // Giữ live stream mới hơn nếu server chưa kịp phản ánh delta cuối cùng
        final preservedLive =
            fetched.live ??
            (_detail.live != null &&
                    _detail.live!.isRunning &&
                    fetched.isRunning
                ? _detail.live
                : null);
        _detail = preservedLive != null
            ? fetched.copyWith(live: preservedLive)
            : fetched;
      }
    });
    _syncClock();
  }

  Future<void> _handleCancel() async {
    final taskId = _detail.taskId;
    if (_cancelling || taskId.isEmpty) return;
    setState(() {
      _cancelling = true;
      _actionError = '';
    });
    final err = widget.onCancelTask != null
        ? await widget.onCancelTask!(taskId)
        : await widget.repository.cancelTask(widget.serverAddress, taskId);
    if (!mounted) return;
    await _reconcile();
    if (!mounted) return;
    setState(() {
      _cancelling = false;
      if (err != null && err.isNotEmpty) {
        _actionError = err;
      } else {
        widget.onCancelled?.call();
      }
    });
  }

  void _handleStopTurn() {
    if (_stoppingTurn || widget.onStopTurn == null) return;
    setState(() {
      _stoppingTurn = true;
      _actionError = '';
    });
    widget.onStopTurn!.call();
    _stopTurnTimeout?.cancel();
    _stopTurnTimeout = Timer(const Duration(seconds: 12), () {
      if (!mounted || !_stoppingTurn) return;
      final session = widget.source.sessionReader?.call();
      final stillRunning =
          session == null || session.status == AgentStatus.running;
      setState(() {
        _stoppingTurn = false;
        if (!stillRunning) {
          _detail = _detail.copyWith(
            status: session.status,
            clearLive: true,
            finishedAt: DateTime.now(),
          );
        } else {
          _actionError = 'Chưa nhận được xác nhận dừng lượt từ máy chủ. Bạn có thể thử lại.';
        }
      });
      _syncClock();
    });
  }

  Future<void> _handleChangeModel(String newModel) async {
    if (_changingModel || newModel == _detail.assignedModel) return;
    setState(() {
      _changingModel = true;
      _actionError = '';
    });
    String? err;
    if (widget.onChangeModel != null) {
      err = await widget.onChangeModel!(newModel);
    } else {
      final pm = _detail.pmContext;
      if (pm != null) {
        final res = await widget.repository.overridePlanTaskModel(
          widget.serverAddress,
          planId: pm.planId,
          planTaskId: pm.planTaskId,
          model: newModel,
        );
        err = res.error;
      }
    }
    if (!mounted) return;
    await _reconcile();
    if (!mounted) return;
    setState(() {
      _changingModel = false;
      if (err != null && err.isNotEmpty) {
        _actionError = err;
      }
    });
  }

  void _inspectFile(String filePath, GroupedFileChange? change) {
    if (widget.onInspectFileChange != null) {
      widget.onInspectFileChange!(filePath, change);
      return;
    }
    ServerFileBrowserSheet.showFilePreviewAndDiff(
      context,
      filePath: filePath,
      groupedChange: change,
      onDownloadFile: widget.onDownloadFile ?? (_) {},
    );
  }

  @override
  void dispose() {
    _stopTurnTimeout?.cancel();
    _childSub?.cancel();
    _chatSub?.cancel();
    _planSub?.cancel();
    _sessionSub?.cancel();
    _reconnectSub?.cancel();
    _clockTicker.phase.removeListener(_onClockTick);
    _clockTicker.dispose();
    _now.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = reduceMotionOf(context);
    final animDur = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 200);

    final workSteps = [
      for (final s in _detail.steps)
        if (s.type != 'USER_INPUT') s,
    ];
    final actionCount = buildTurnActions(workSteps).length;
    final groupedFiles = _detail.groupedFiles;
    var totalAdded = 0;
    var totalRemoved = 0;
    for (final f in groupedFiles) {
      totalAdded += f.addedLines;
      totalRemoved += f.removedLines;
    }
    final statusColor = _statusAccent(context, _detail);
    final modelInfo = _detail.modelInfo;
    final brand =
        AiBrand.ofModel(modelInfo.rawId) ??
        AiBrand.ofProviderKey(modelInfo.providerKey);
    final pm = _detail.pmContext;
    final modelChoices = {
      if (_detail.assignedModel.isNotEmpty) _detail.assignedModel,
      ...widget.availableModels,
    }.toList();

    return Column(
      key: const Key('subagent-detail-view'),
      children: [
        // 1. STICKY HEADER
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 8, 10, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Dòng 1: Icon trạng thái + Tiêu đề + Status Pill + Làm mới + Đóng
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  _StatusIndicatorIcon(detail: _detail, color: statusColor),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      _detail.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w800,
                        letterSpacing: -0.2,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  _StatusPill(
                    label: _detail.statusLabel,
                    color: statusColor,
                    running: _detail.isRunning,
                  ),
                  if (!_detail.isRoot)
                    IconButton(
                      key: const Key('subagent-detail-refresh'),
                      tooltip: 'Đối soát từ máy chủ',
                      onPressed: _refreshing ? null : _reconcile,
                      visualDensity: VisualDensity.compact,
                      icon: _refreshing
                          ? const SizedBox(
                              width: 15,
                              height: 15,
                              child: ThrottledSpinner(strokeWidth: 2),
                            )
                          : const Icon(Icons.refresh_rounded, size: 19),
                    ),
                  if (widget.onClose != null)
                    IconButton(
                      key: const Key('subagent-detail-close'),
                      tooltip: 'Đóng',
                      onPressed: widget.onClose,
                      visualDensity: VisualDensity.compact,
                      icon: const Icon(Icons.close_rounded, size: 20),
                    ),
                ],
              ),
              const SizedBox(height: 8),

              // Dòng 2: Metadata Chips — Model thực thi · Mức độ suy nghĩ · Vai trò · Wave/Tầng · Repo
              Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  _MetaChip(
                    key: const Key('subagent-model-chip'),
                    icon: Icons.memory_rounded,
                    leading: brand == null
                        ? null
                        : AiBrandIcon(brand: brand, size: 13),
                    label: modelInfo.providerLabel.isNotEmpty
                        ? '${modelInfo.providerLabel} · ${modelInfo.displayModel}'
                        : modelInfo.displayModel,
                    tint: brand?.color ?? scheme.primary,
                  ),
                  if (modelInfo.hasModel && modelInfo.providerLabel.isNotEmpty)
                    _MetaChip(
                      key: const Key('subagent-account-chip'),
                      icon: modelInfo.accountId == null
                          ? Icons.account_circle_outlined
                          : Icons.inventory_2_outlined,
                      label: _accountChipLabel(modelInfo),
                      // Cùng màu chủ đạo của hãng với chip model (Main và Sandbox đều vậy)
                      tint: brand?.color ?? scheme.primary,
                    ),
                  _MetaChip(
                    key: const Key('subagent-effort-chip'),
                    icon: Icons.psychology_alt_rounded,
                    label: 'Suy nghĩ: ${modelInfo.effortLabel}',
                    tint:
                        brand?.color ??
                        _effortColor(context, modelInfo.effortKey),
                  ),
                  if (_detail.role.isNotEmpty)
                    _MetaChip(
                      icon: Icons.badge_outlined,
                      label: _cleanRole(_detail.role),
                    ),
                  if (pm != null)
                    _MetaChip(
                      icon: Icons.waves_rounded,
                      label: 'Wave ${pm.wave + 1} · ${pm.complexityLabel}',
                    )
                  else if (_detail.depth > 0)
                    _MetaChip(
                      icon: Icons.layers_outlined,
                      label: 'Tầng ${_detail.depth}',
                    ),
                  if (_detail.targetRepo.isNotEmpty)
                    _MetaChip(
                      icon: Icons.folder_outlined,
                      label: _detail.targetRepo,
                      monospace: true,
                    ),
                  if (_detail.fallbackAttempts > 0)
                    _MetaChip(
                      icon: Icons.swap_horiz_rounded,
                      label: 'Fallback ×${_detail.fallbackAttempts}',
                      tint: context.status.warning,
                    ),
                  if (pm != null && pm.retriesUsed > 0)
                    _MetaChip(
                      icon: Icons.replay_rounded,
                      label: 'Thử lại ×${pm.retriesUsed}',
                      tint: context.status.warning,
                    ),
                ],
              ),

              // Đổi model trực tiếp (chỉ hiện khi PM plan đang chờ duyệt)
              if (widget.canEditModel && modelChoices.isNotEmpty) ...[
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: DropdownButtonFormField<String>(
                        key: const Key('subagent-model-override-dropdown'),
                        initialValue: _detail.assignedModel.isNotEmpty
                            ? _detail.assignedModel
                            : modelChoices.first,
                        isExpanded: true,
                        decoration: InputDecoration(
                          isDense: true,
                          labelText: _changingModel
                              ? 'Đang đổi model…'
                              : 'Đổi model thực thi (trước khi duyệt)',
                          border: const OutlineInputBorder(),
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 8,
                          ),
                        ),
                        items: [
                          for (final m in modelChoices)
                            DropdownMenuItem(value: m, child: Text(m)),
                        ],
                        onChanged: _changingModel
                            ? null
                            : (v) {
                                if (v != null) unawaited(_handleChangeModel(v));
                              },
                      ),
                    ),
                    if (_changingModel) ...[
                      const SizedBox(width: 10),
                      const SizedBox(
                        width: 18,
                        height: 18,
                        child: ThrottledSpinner(strokeWidth: 2),
                      ),
                    ],
                  ],
                ),
              ],
              const SizedBox(height: 10),

              // Dòng 3: Metric Strip — 4 chỉ số quét nhanh (Thời lượng · Token · Actions · File Change)
              ValueListenableBuilder<DateTime>(
                valueListenable: _now,
                builder: (_, now, _) {
                  final elapsed = _detail.elapsedAt(now);
                  final durationText = elapsed != null
                      ? formatSubagentDuration(elapsed)
                      : '—';
                  final tokenSub = _detail.totalTokens > 0
                      ? 'In ${formatCompactTokens(_detail.totalInputTokens)} · Out ${formatCompactTokens(_detail.totalOutputTokens)}'
                      : (_detail.contextTokens > 0
                            ? 'Ngữ cảnh ${formatCompactTokens(_detail.contextTokens)}'
                            : 'Chưa có');
                  final filesSub = (totalAdded > 0 || totalRemoved > 0)
                      ? '+$totalAdded / -$totalRemoved'
                      : (pm != null && pm.scopeFiles.isNotEmpty
                            ? 'Phạm vi ${pm.scopeFiles.length} tệp'
                            : 'Chưa đổi');
                  return Row(
                    children: [
                      Expanded(
                        child: _MetricTile(
                          key: const Key('subagent-metric-duration'),
                          icon: Icons.timer_outlined,
                          label: 'Thời lượng',
                          value: durationText,
                          sublabel: _detail.isRunning ? 'Đang chạy' : 'Tổng',
                          accent: _detail.isRunning ? statusColor : null,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: _MetricTile(
                          key: const Key('subagent-metric-tokens'),
                          icon: Icons.token_outlined,
                          label: 'Token',
                          value: formatCompactTokens(_detail.totalTokens),
                          sublabel: tokenSub,
                          onTap: () =>
                              setState(() => _activeTab = _DetailTab.prompt),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: _MetricTile(
                          key: const Key('subagent-metric-actions'),
                          icon: Icons.bolt_rounded,
                          label: 'Actions',
                          value: '$actionCount',
                          sublabel: '${_detail.totalSteps} bước',
                          onTap: () =>
                              setState(() => _activeTab = _DetailTab.actions),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: _MetricTile(
                          key: const Key('subagent-metric-files'),
                          icon: Icons.difference_outlined,
                          label: 'Tệp đổi',
                          value: '${groupedFiles.length}',
                          sublabel: filesSub,
                          accent: groupedFiles.isNotEmpty
                              ? context.status.success
                              : null,
                          onTap: () =>
                              setState(() => _activeTab = _DetailTab.files),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ],
          ),
        ),

        // 2. KHU VỰC LIVE ACTIVITY / LỖI / TÓM TẮT (chuyển trạng thái tại chỗ)
        AnimatedSize(
          duration: animDur,
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_actionError.isNotEmpty)
                _InlineErrorBanner(
                  key: const Key('subagent-action-error'),
                  message: _actionError,
                  onDismiss: () => setState(() => _actionError = ''),
                ),
              if (_detail.isRunning)
                _buildLiveActivityCard(context, statusColor),
              if (!_detail.isRunning && _detail.error.trim().isNotEmpty)
                _InlineErrorBanner(
                  key: const Key('subagent-detail-error'),
                  message: 'Lỗi: ${_detail.error.trim()}',
                ),
              if (!_detail.isRunning && _detail.summary.trim().isNotEmpty)
                _buildSummaryCard(context),
            ],
          ),
        ),

        // 3. SEGMENTED CONTROL (3 TAB RÕ RÀNG)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: Container(
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest.withValues(alpha: 0.65),
              borderRadius: BorderRadius.circular(11),
            ),
            child: Row(
              children: [
                Expanded(
                  child: _SegmentButton(
                    key: const Key('subagent-tab-actions'),
                    label: 'Actions',
                    count: actionCount,
                    selected: _activeTab == _DetailTab.actions,
                    onTap: () =>
                        setState(() => _activeTab = _DetailTab.actions),
                  ),
                ),
                Expanded(
                  child: _SegmentButton(
                    key: const Key('subagent-tab-files'),
                    label: 'Tệp đổi',
                    count: groupedFiles.length,
                    selected: _activeTab == _DetailTab.files,
                    onTap: () => setState(() => _activeTab = _DetailTab.files),
                  ),
                ),
                Expanded(
                  child: _SegmentButton(
                    key: const Key('subagent-tab-prompt'),
                    label: 'Prompt & Cấu hình',
                    selected: _activeTab == _DetailTab.prompt,
                    onTap: () => setState(() => _activeTab = _DetailTab.prompt),
                  ),
                ),
              ],
            ),
          ),
        ),
        const Divider(height: 1),

        // 4. NỘI DUNG TAB
        Expanded(
          child: AnimatedSwitcher(
            duration: animDur,
            child: switch (_activeTab) {
              _DetailTab.actions => SubagentActionsTab(
                key: const ValueKey('tab-actions'),
                detail: _detail,
                baseUrl: widget.serverAddress,
                onDownloadFile: widget.onDownloadFile,
                scrollController: widget.scrollController,
                onTapAction: (action) => showAgentStepDetailSheet(
                  context,
                  action,
                  onInspectFileChange: _inspectFile,
                  onDownloadFile: widget.onDownloadFile,
                ),
              ),
              _DetailTab.files => SubagentFilesTab(
                key: const ValueKey('tab-files'),
                detail: _detail,
                scrollController: widget.scrollController,
                onInspectFileChange: _inspectFile,
                onDownloadFile: widget.onDownloadFile,
              ),
              _DetailTab.prompt => SubagentPromptTab(
                key: const ValueKey('tab-prompt'),
                detail: _detail,
                scrollController: widget.scrollController,
              ),
            },
          ),
        ),
      ],
    );
  }

  Widget _buildLiveActivityCard(BuildContext context, Color statusColor) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final live = _detail.live;
    final liveText = live?.streamingText.trim() ?? '';
    final liveThinking = live?.thinkingText.trim() ?? '';
    final actionHeadline = _detail.currentActionText.isNotEmpty
        ? _detail.currentActionText
        : (live?.activeStepType == 'thinking'
              ? 'Đang suy luận…'
              : 'Đang thực thi tác vụ…');

    return Container(
      key: const Key('subagent-live-card'),
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: statusColor.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              SizedBox(
                width: 13,
                height: 13,
                child: ThrottledSpinner(strokeWidth: 2, color: statusColor),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  actionHeadline,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.labelMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: scheme.onSurface,
                  ),
                ),
              ),
              if (_detail.currentToolName.isNotEmpty) ...[
                const SizedBox(width: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.primary.withAlpha(26),
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Text(
                    _detail.currentToolName,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: scheme.primary,
                    ),
                  ),
                ),
              ],
              if (_detail.isDelegated && _detail.taskId.isNotEmpty) ...[
                const SizedBox(width: 8),
                FilledButton.tonalIcon(
                  key: const Key('subagent-cancel-btn'),
                  onPressed: _cancelling ? null : _handleCancel,
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    foregroundColor: scheme.error,
                    backgroundColor: scheme.error.withValues(alpha: 0.14),
                  ),
                  icon: _cancelling
                      ? SizedBox(
                          width: 12,
                          height: 12,
                          child: ThrottledSpinner(
                            strokeWidth: 2,
                            color: scheme.error,
                          ),
                        )
                      : const Icon(Icons.stop_circle_outlined, size: 15),
                  label: Text(
                    _cancelling ? 'Đang hủy…' : 'Hủy',
                    style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ] else if (_detail.isRoot && widget.onStopTurn != null) ...[
                const SizedBox(width: 8),
                FilledButton.tonalIcon(
                  key: const Key('subagent-stop-turn-btn'),
                  onPressed: _stoppingTurn ? null : _handleStopTurn,
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    foregroundColor: scheme.error,
                    backgroundColor: scheme.error.withValues(alpha: 0.14),
                  ),
                  icon: _stoppingTurn
                      ? SizedBox(
                          width: 12,
                          height: 12,
                          child: ThrottledSpinner(
                            strokeWidth: 2,
                            color: scheme.error,
                          ),
                        )
                      : const Icon(Icons.stop_circle_outlined, size: 15),
                  label: Text(
                    _stoppingTurn ? 'Đang dừng…' : 'Dừng tác vụ',
                    style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: ThrottledLinearProgress(minHeight: 3, color: statusColor),
          ),
          if (liveThinking.isNotEmpty) ...[
            const SizedBox(height: 8),
            InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () =>
                  setState(() => _thinkingExpanded = !_thinkingExpanded),
              child: Row(
                children: [
                  Icon(
                    Icons.psychology_alt_rounded,
                    size: 13,
                    color: scheme.tertiary,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    (live != null && live.thinkingTokens > 0)
                        ? 'Đang suy nghĩ (live · ${formatCompactTokens(live.thinkingTokens)} tok)'
                        : 'Đang suy nghĩ (live)',
                    style: textTheme.labelSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: scheme.tertiary,
                    ),
                  ),
                  const Spacer(),
                  Icon(
                    _thinkingExpanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 16,
                    color: scheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
            if (_thinkingExpanded) ...[
              const SizedBox(height: 4),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerLowest,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 110),
                  child: SingleChildScrollView(
                    reverse: true,
                    child: SelectableText(
                      liveThinking,
                      key: const Key('subagent-live-thinking-text'),
                      style: textTheme.bodySmall?.copyWith(
                        fontStyle: FontStyle.italic,
                        color: scheme.onSurfaceVariant,
                        height: 1.35,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ],
          if (live != null && live.isRunning) ...[
            const SizedBox(height: 8),
            Container(
              key: const ValueKey('pm-task-live'),
              width: double.infinity,
              padding: const EdgeInsets.all(9),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerLowest,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: scheme.outlineVariant.withAlpha(65)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        'Live output',
                        style: textTheme.labelSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: statusColor,
                        ),
                      ),
                      const Spacer(),
                      if (liveText.isNotEmpty) ...[
                        InkWell(
                          borderRadius: BorderRadius.circular(6),
                          onTap: () {
                            Clipboard.setData(ClipboardData(text: liveText));
                            ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                              const SnackBar(
                                content: Text('Đã sao chép live text'),
                                duration: Duration(seconds: 1),
                              ),
                            );
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 2,
                            ),
                            child: Icon(
                              Icons.copy_rounded,
                              size: 13,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                        InkWell(
                          borderRadius: BorderRadius.circular(6),
                          onTap: () =>
                              setState(() => _liveExpanded = !_liveExpanded),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 2,
                            ),
                            child: Icon(
                              _liveExpanded
                                  ? Icons.unfold_less_rounded
                                  : Icons.unfold_more_rounded,
                              size: 15,
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 4),
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: _liveExpanded ? 260 : 120,
                    ),
                    child: SingleChildScrollView(
                      reverse: true,
                      child: SelectableText(
                        liveText.isEmpty ? 'Đang xử lý…' : liveText,
                        key: const ValueKey('pm-task-live-text'),
                        style: TextStyle(
                          fontFamily: liveText.isEmpty ? null : 'monospace',
                          fontSize: 11.5,
                          height: 1.4,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSummaryCard(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Container(
      key: const Key('subagent-summary-card'),
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: context.status.success.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(11),
        border: Border.all(
          color: context.status.success.withValues(alpha: 0.35),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            onTap: () => setState(() => _summaryExpanded = !_summaryExpanded),
            child: Row(
              children: [
                Icon(
                  Icons.task_alt_rounded,
                  size: 15,
                  color: context.status.success,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'Tóm tắt kết quả',
                    style: textTheme.labelMedium?.copyWith(
                      fontWeight: FontWeight.w800,
                      color: context.status.success,
                    ),
                  ),
                ),
                Icon(
                  _summaryExpanded
                      ? Icons.expand_less_rounded
                      : Icons.expand_more_rounded,
                  size: 17,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
          const SizedBox(height: 5),
          SelectableText(
            _detail.summary.trim(),
            maxLines: _summaryExpanded ? null : 3,
            style: textTheme.bodySmall?.copyWith(height: 1.4),
          ),
        ],
      ),
    );
  }

  /// Loại bỏ phần model lặp trong chuỗi role kiểu `"backend · gpt-6.2-sol-high"` để không hiện trùng với chip Model.
  static String _cleanRole(String raw) {
    final parts = raw
        .split('·')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (parts.isEmpty) return raw;
    return parts.first;
  }

  static Color _statusAccent(BuildContext context, SubagentDetail detail) {
    if (detail.isPlanned) return context.status.warning;
    switch (detail.status) {
      case AgentStatus.running:
        return context.status.success;
      case AgentStatus.waiting:
      case AgentStatus.blocked:
        return context.status.warning;
      case AgentStatus.error:
      case AgentStatus.interrupted:
        return Theme.of(context).colorScheme.error;
      case AgentStatus.cancelled:
      case AgentStatus.idle:
        return Theme.of(context).colorScheme.outline;
      case AgentStatus.completed:
        return context.status.success;
    }
  }

  static Color _effortColor(BuildContext context, String effortKey) {
    final scheme = Theme.of(context).colorScheme;
    switch (effortKey) {
      case 'max':
      case 'xhigh':
        return scheme.tertiary;
      case 'high':
        return scheme.primary;
      case 'medium':
        return context.status.warning;
      case 'low':
      case 'minimal':
      case 'none':
        return scheme.onSurfaceVariant;
      default:
        return scheme.onSurfaceVariant;
    }
  }
}

class _StatusIndicatorIcon extends StatelessWidget {
  const _StatusIndicatorIcon({required this.detail, required this.color});

  final SubagentDetail detail;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 34,
      height: 34,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      alignment: Alignment.center,
      child: detail.isRunning
          ? SizedBox(
              width: 16,
              height: 16,
              child: ThrottledSpinner(strokeWidth: 2, color: color),
            )
          : Icon(
              switch (detail.status) {
                AgentStatus.completed => Icons.check_circle_rounded,
                AgentStatus.error ||
                AgentStatus.interrupted => Icons.error_outline_rounded,
                AgentStatus.cancelled => Icons.stop_circle_outlined,
                AgentStatus.blocked => Icons.block_rounded,
                _ => Icons.hub_rounded,
              },
              size: 18,
              color: color,
            ),
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({
    required this.label,
    required this.color,
    required this.running,
  });

  final String label;
  final Color color;
  final bool running;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.45), width: 0.8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w800,
              letterSpacing: 0.3,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

class _MetaChip extends StatelessWidget {
  const _MetaChip({
    super.key,
    required this.icon,
    required this.label,
    this.leading,
    this.tint,
    this.monospace = false,
  });

  final IconData icon;

  /// Thay [icon] khi có (biểu tượng hãng AI).
  final Widget? leading;
  final String label;
  final Color? tint;
  final bool monospace;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fg = tint ?? scheme.onSurfaceVariant;
    final bg = tint != null
        ? tint!.withValues(alpha: 0.13)
        : scheme.surfaceContainerHighest.withValues(alpha: 0.7);
    final border = tint != null
        ? tint!.withValues(alpha: 0.35)
        : scheme.outlineVariant.withValues(alpha: 0.5);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: border, width: 0.7),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          leading ?? Icon(icon, size: 12.5, color: fg),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: monospace ? 'monospace' : null,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: tint != null ? fg : scheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MetricTile extends StatelessWidget {
  const _MetricTile({
    super.key,
    required this.icon,
    required this.label,
    required this.value,
    required this.sublabel,
    this.accent,
    this.onTap,
  });

  final IconData icon;
  final String label;
  final String value;
  final String sublabel;
  final Color? accent;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: scheme.outlineVariant.withAlpha(75)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(icon, size: 12, color: accent ?? scheme.onSurfaceVariant),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 3),
            Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 14.5,
                fontWeight: FontWeight.w800,
                color: accent ?? scheme.onSurface,
              ),
            ),
            Text(
              sublabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10, color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}

class _SegmentButton extends StatelessWidget {
  const _SegmentButton({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.count,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final int? count;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: AnimatedContainer(
        duration: reduceMotionOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? scheme.surfaceContainer : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          boxShadow: selected
              ? [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.12),
                    blurRadius: 4,
                    offset: const Offset(0, 1),
                  ),
                ]
              : null,
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                  color: selected ? scheme.onSurface : scheme.onSurfaceVariant,
                ),
              ),
            ),
            if (count != null) ...[
              const SizedBox(width: 5),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: selected
                      ? scheme.primary.withValues(alpha: 0.16)
                      : scheme.outlineVariant.withValues(alpha: 0.35),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  '$count',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w800,
                    color: selected ? scheme.primary : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _InlineErrorBanner extends StatelessWidget {
  const _InlineErrorBanner({super.key, required this.message, this.onDismiss});

  final String message;
  final VoidCallback? onDismiss;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
      decoration: BoxDecoration(
        color: scheme.errorContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Icon(
            Icons.error_outline_rounded,
            size: 16,
            color: scheme.onErrorContainer,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: SelectableText(
              message,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: scheme.onErrorContainer),
            ),
          ),
          if (onDismiss != null)
            IconButton(
              onPressed: onDismiss,
              visualDensity: VisualDensity.compact,
              icon: Icon(
                Icons.close_rounded,
                size: 15,
                color: scheme.onErrorContainer,
              ),
            ),
        ],
      ),
    );
  }
}
