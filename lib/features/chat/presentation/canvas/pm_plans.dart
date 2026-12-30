part of '../chat_canvas_view.dart';

extension _CanvasExtPmPlans on _ChatCanvasViewState {
  /// Tải lại kế hoạch PM của conversation đang mở. Gọi khi mở conversation, khi session đổi, và khi banner
  /// nhận sự kiện `pm:plan:update`. Phản hồi cũ (conversation đã đổi) bị bỏ.
  Future<void> _refreshPmPlans() async {
    final cid = widget.session?.id ?? '';
    final address = widget.serverBaseUrl;
    final request = ++_pmPlansRequest;
    if (cid.isEmpty || address.isEmpty || widget.isNewConversationMode) {
      if (_pmPlans.isNotEmpty) _applyState(() => _pmPlans = const <PmPlan>[]);
      return;
    }
    final plans = await widget.pmPlansRepository.fetchPlansForParent(
      address,
      parentConversationId: cid,
    );
    if (!mounted || request != _pmPlansRequest) return;
    final filtered = [
      for (final p in plans)
        if (p.parentConversationId == cid || p.rootConversationId == cid) p,
    ];
    _pruneServerUnlockedPlanIds(filtered);
    _applyState(() {
      _pmPlans = filtered;
    });
  }

  /// Giữ trạng thái hủy ở canvas vì thẻ có thể chuyển lượt hoặc bị cuộn khỏi màn hình.
  Future<void> _cancelPmPlan(String planId) async {
    final sid = widget.session?.id;
    final token = _conversationActionToken;
    bool canCancel() =>
        mounted &&
        token == _conversationActionToken &&
        !_isSyncLocked &&
        _cancellingPmPlanId == null &&
        _pmPlans.any((p) => p.planId == planId && p.isChatLocking);
    if (sid == null || !canCancel()) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('pm-cancel-plan-confirm'),
        title: const Text('Hủy kế hoạch PM?'),
        content: const Text(
          'Mọi tiến trình con đang chạy sẽ bị ngắt ngay và kế hoạch được đóng. '
          'Việc đã làm xong vẫn được giữ lại.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Giữ lại'),
          ),
          FilledButton(
            key: const Key('pm-cancel-plan-confirm-button'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Hủy kế hoạch'),
          ),
        ],
      ),
    );
    if (confirmed != true || !canCancel()) return;
    _applyState(() => _cancellingPmPlanId = planId);
    try {
      final res = await widget.pmPlansRepository.cancelPlan(
        widget.serverBaseUrl,
        planId: planId,
      );
      if (!mounted || token != _conversationActionToken) return;
      final error = res.error;
      if (error != null && error.isNotEmpty) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(content: Text(error), backgroundColor: context.scheme.error),
        );
      }
      await _reconcilePmLock(sid, token);
    } finally {
      if (mounted && token == _conversationActionToken) {
        _applyState(() => _cancellingPmPlanId = null);
      }
    }
  }

  /// Kế hoạch được lập trong lượt này (thời điểm gọi `delegate_submit_plan` thuộc lượt, hoặc khe ngay sau
  /// lượt đó). Kế hoạch đã từ chối không hiện.
  List<PmPlan> _pmPlansOfTurn(_ChatTurnGroup turn) {
    if (_pmPlans.isEmpty) return const <PmPlan>[];
    final span = turnSpan(
      agentSteps: turn.agentSteps,
      userStep: turn.userStep,
      nextStart: turn.nextTurnStart,
    );
    return [
      for (final plan in _pmPlans)
        if (plan.status != 'rejected' && _pmPlanInTurn(plan, span)) plan,
    ];
  }

  /// Kế hoạch hiện chip Sơ đồ phân rã ở hàng actions của lượt: kế hoạch lập trong lượt, cộng kế hoạch mà
  /// tool PM trong lượt đã tác động tới (`pm_add_task`, `delegate_reply`... theo `planId`/`taskId`). Kế hoạch
  /// đã từ chối không hiện. Banner không dùng danh sách này (tránh thẻ duyệt lặp lại ở mọi lượt).
  List<PmPlan> _pmPlanChipsOfTurn(_ChatTurnGroup turn) {
    if (_pmPlans.isEmpty) return const <PmPlan>[];
    final createdIds = {for (final plan in _pmPlansOfTurn(turn)) plan.planId};
    return [
      for (final plan in _pmPlans)
        if (plan.status != 'rejected' &&
            (createdIds.contains(plan.planId) || turn.pmChanges.matches(plan)))
          plan,
    ];
  }

  /// Banner của kế hoạch (agy, Claude, PM) nằm TRONG bong bóng lượt AI, không ở thanh ghim trên cùng:
  /// - agy: plan đang chờ phản hồi (`requestFeedback`) và Claude: plan/câu hỏi đang chờ, chỉ ở lượt cuối
  /// - PM: thẻ đang hoạt động thuộc lượt AI gần nhất liên quan tới kế hoạch.
  List<Widget> _planBannersOfTurn(
    BuildContext context,
    _ChatTurnGroup turn, {
    required bool isLastTurn,
  }) {
    final session = widget.session;
    final sid = session?.id ?? '';
    final banners = <Widget>[];
    if (isLastTurn) {
      for (final plan in session?.pendingPlans ?? const <PlanArtifactInfo>[]) {
        if (!plan.requestFeedback) continue;
        banners.add(
          Padding(
            key: ValueKey('agy-plan-banner-${plan.fileName}'),
            padding: const EdgeInsets.only(bottom: 6),
            child: _buildPlanBanner(context, plan),
          ),
        );
      }
      final claude = widget.pendingClaudeInteraction;
      if (claude != null &&
          widget.onRespondClaudeInteraction != null &&
          claude.conversationId == sid &&
          !_ChatCanvasViewState._isTurnRunning(widget)) {
        banners.add(
          Padding(
            key: const ValueKey('claude-interaction-banner'),
            padding: const EdgeInsets.only(bottom: 6),
            child: _buildClaudeInteractionBanner(context, claude),
          ),
        );
      }
    }
    if (sid.isNotEmpty) {
      final syncLocked = _isSyncLocked;
      for (final plan in _pmPlansOfBannerTurn(turn)) {
        banners.add(
          Padding(
            key: ValueKey('pm-plan-banner-${plan.planId}'),
            padding: const EdgeInsets.only(bottom: 6),
            child: _lockInteractiveArea(
              locked: syncLocked,
              child: PmPlanBannerCard(
                serverAddress: widget.serverBaseUrl,
                conversationId: sid,
                initialPlan: plan,
                repository: widget.pmPlansRepository,
                connectEvents: widget.connectEvents,
                onChanged: _refreshPmPlans,
                onCancelPlan: _cancelPmPlan,
                cancelling: _cancellingPmPlanId == plan.planId,
                currentModel: widget.selectedModel,
                initialCoordinatorStream: widget.activeStream,
                onCoordinatorSwitched: (model, _, _) {
                  widget.onSelectModel(model);
                  _refreshPmPlans();
                },
              ),
            ),
          ),
        );
      }
    }
    return banners;
  }

  /// Kế hoạch đang hoạt động mà thẻ kế hoạch nằm ở [turn]: lượt AI GẦN NHẤT lập kế hoạch hoặc dùng tool MCP
  /// liên quan tới nó (`delegate_submit_plan`, `pm_*`, `delegate_*` theo `planId`/`taskId`, và tool đọc như
  /// `pm_next_event`, `delegate_plan_status`). Nhờ vậy thẻ đi theo lượt mới nhất của điều phối viên thay vì
  /// ở lại lượt cũ. Không có lượt nào khớp thì rơi về lượt lập kế hoạch (theo thời điểm tạo).
  List<PmPlan> _pmPlansOfBannerTurn(_ChatTurnGroup turn) {
    if (_pmPlans.isEmpty) return const <PmPlan>[];
    final result = <PmPlan>[];
    final sid = widget.session?.id;
    for (final plan in _pmPlans) {
      if (!plan.isActive ||
          (plan.parentConversationId != sid &&
              plan.rootConversationId != sid)) {
        continue;
      }
      if (identical(_pmPlanBannerTurn(plan), turn)) result.add(plan);
    }
    return result;
  }

  /// So sánh trực tiếp nhóm vì agy có thể dùng lại cùng stepIndex ở hai lượt.
  _ChatTurnGroup? _pmPlanBannerTurn(PmPlan plan) {
    // Khi chưa tải tới lượt liên quan, vẫn cần chỗ hủy kế hoạch đang chạy.
    // Nạp thêm lịch sử sẽ đưa thẻ về lượt khớp, mỗi kế hoạch chỉ có một thẻ.
    _ChatTurnGroup? latestAi;
    for (final turn in _cachedAllTurns.reversed.take(_loadedTurnCount)) {
      if (turn.agentSteps.isEmpty) continue;
      latestAi ??= turn;
      if (turn.pmReferences.matches(plan)) return turn;
      final span = turnSpan(
        agentSteps: turn.agentSteps,
        userStep: turn.userStep,
        nextStart: turn.nextTurnStart,
      );
      if (_pmPlanInTurn(plan, span)) return turn;
    }
    return plan.isChatLocking ? latestAi : null;
  }

  bool _pmPlanInTurn(PmPlan plan, TurnSpan span) {
    final at = DateTime.tryParse(plan.createdAt);
    return at != null && atTimeInTurn(at, span);
  }

  /// Chip "Sơ đồ phân rã" ở hàng actions của thẻ AI: mở sơ đồ của kế hoạch PM đã lập trong lượt này
  Widget _buildPmPlanChip(
    BuildContext context,
    PmPlan plan,
    ChatChipSize size,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final accent = switch (plan.status) {
      'completed' => context.status.success,
      'needs_fix' => context.status.warning,
      'failed' || 'unresolved' => colorScheme.error,
      'cancelled' || 'rejected' => colorScheme.outline,
      _ => colorScheme.primary,
    };
    return ChatChip(
      key: Key('chat-turn-pm-plan-${plan.planId}'),
      size: size,
      icon: Icons.account_tree_rounded,
      iconColor: accent,
      borderColor: accent.withAlpha(150),
      label: 'Sơ đồ phân rã · ${plan.tasks.length} việc',
      onTap: () => Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => PmPlanMapScreen(
            serverAddress: widget.serverBaseUrl,
            initialPlan: plan,
            currentModel: widget.selectedModel,
            initialCoordinatorStream: widget.activeStream,
          ),
        ),
      ),
    );
  }
}
