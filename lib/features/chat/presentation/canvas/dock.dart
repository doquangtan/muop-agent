part of '../chat_canvas_view.dart';

extension _CanvasExtDock on _ChatCanvasViewState {
  /// Quyết định chờ xác nhận của conversation đang mở (null nếu không có)
  RetryDecision? _currentRetryDecision() {
    final sid = widget.session?.id;
    if (sid == null) return null;
    for (final d in widget.pendingRetryDecisions) {
      if (d.conversationId == sid) return d;
    }
    return null;
  }

  /// Hẹn gửi lại quyết định của conversation đang mở (từ thẻ trong thanh ghim)
  Future<void> _confirmRetryDecision(bool autoRetry) async {
    if (_isSyncLocked) return;
    final confirm = widget.onConfirmRetryDecision;
    if (confirm == null) return;
    final actionToken = _conversationActionToken;
    final result = await confirm(autoRetry);
    if (!mounted || result.ok || actionToken != _conversationActionToken) {
      return;
    }
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(result.message),
        backgroundColor: context.scheme.error,
      ),
    );
  }

  Future<void> _dismissRetryDecision() async {
    if (_isSyncLocked) return;
    await widget.onDismissRetryDecision?.call();
  }

  /// Thông tin yêu cầu xác minh tài khoản agy đang hiệu lực ở màn chat hiện tại (null nếu bình thường).
  /// Chỉ hiện ở phiên agy / màn chung, không hiện trên phiên Claude thuần (trừ khi chính stream hiện tại báo lỗi).
  ({String url, String message})? _activeAgyVerification() {
    final stream = widget.activeStream;
    if (stream != null && stream.needsVerification) {
      return (url: stream.verificationUrl, message: stream.error);
    }
    final scope = widget.quotaScope;
    if (scope == kQuotaProviderClaude || scope == kOpencodeProvider) {
      return null;
    }
    final key = scope.isEmpty ? kQuotaProviderAgy : scope;
    final report = widget.quotaReports[key];
    if (report != null && report.needsVerification) {
      return (url: report.verificationUrl, message: report.error);
    }
    return null;
  }

  /// Thanh ghim nổi phía trên (ngay dưới Header, giống Pinned Message của Telegram):
  /// - Xác minh tài khoản agy / Kế hoạch chờ duyệt / Câu hỏi Claude / Retry / Cảnh báo gián đoạn / Git push
  /// - Hoặc thanh tóm tắt task đang chạy / số tệp đã cập nhật
  Widget _buildTopPinnedGlassBar(
    BuildContext context,
    bool isMobile,
    bool isTurnRunning,
  ) {
    final agyVerification = _activeAgyVerification();
    final reduceMotion = reduceMotionOf(context);
    final verifDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 240);
    final Widget verificationSwitcher = AnimatedSwitcher(
      duration: verifDuration,
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      transitionBuilder: (child, anim) => reduceMotion
          ? child
          : FadeTransition(
              opacity: anim,
              child: SizeTransition(
                sizeFactor: anim,
                alignment: Alignment.topCenter,
                child: child,
              ),
            ),
      child: agyVerification == null
          ? const SizedBox.shrink(key: ValueKey('no-verif'))
          : Padding(
              key: ValueKey('verif-${agyVerification.url}'),
              padding: const EdgeInsets.only(bottom: 6),
              child: AgyVerificationBanner(
                url: agyVerification.url,
                message: agyVerification.message,
                onRecheck: widget.onRecheckAgyVerification,
              ),
            ),
    );
    final Widget verificationArea = reduceMotion
        ? verificationSwitcher
        : AnimatedSize(
            duration: verifDuration,
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: verificationSwitcher,
          );
    final gitSync =
        widget.session?.gitSyncStatus ??
        widget.selectedProject?.gitSyncStatus ??
        widget.projects
            .where(
              (p) =>
                  p.name == widget.session?.projectName ||
                  p.path == widget.session?.projectPath,
            )
            .firstOrNull
            ?.gitSyncStatus;
    final showGitPushPrompt =
        gitSync != null &&
        gitSync.isAhead &&
        gitSync.aheadCount > 0 &&
        _dismissedGitAheadHash != gitSync.lastCommitHash;

    final showInterrupted =
        widget.session != null &&
        (widget.session!.isInterrupted ||
            widget.session!.status == AgentStatus.interrupted);

    final taskPanel = _buildTaskRunningPanel(context, isMobile, isTurnRunning);
    final retryDecision = _currentRetryDecision();
    final retry = widget.pendingRetry;
    final retryCancel = widget.onCancelRetry;
    // Đếm ngược (gửi lại và hẹn giờ) đặt chung ở thanh ghim, không nằm trong composer,
    // để luôn hiện kể cả khi khung nhập đang thu gọn lúc lượt chạy
    final sid = widget.session?.id;
    final showRetry =
        retry != null && retryCancel != null && retry.conversationId == sid;
    final schedules = sid == null
        ? const <ScheduledSend>[]
        : widget.pendingSchedules
              .where((s) => s.conversationId == sid)
              .toList();

    // Khu vực lịch gửi lại: thẻ quyết định ↔ đếm ngược ↔ trống. Đổi trạng thái có animation,
    // không đổi chỗ: thẻ quyết định biến thành đếm ngược ngay tại vị trí đó.
    final syncLocked = _isSyncLocked;
    final actionToken = _conversationActionToken;
    final decisionBusy = widget.decisionBusyConversationIds.contains(sid);
    final String retryPhase = showRetry
        ? 'countdown-${retry.conversationId}-${retry.attempt}'
        : retryDecision != null
        ? 'decision-${retryDecision.key}'
        : 'none';
    final Widget retryWidget = showRetry
        ? Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: _lockInteractiveArea(
              locked: syncLocked,
              child: PendingSendStrip(
                icon: Icons.hourglass_top_rounded,
                title: retry.sending
                    ? 'Đang gửi lại tin nhắn'
                    : 'Đã chạm giới hạn · tự gửi lại',
                subtitle: [
                  'lần ${retry.attempt}/${retry.maxAttempts}',
                  if (!retry.sending) retryWaitLine(retry),
                ].where((e) => e.isNotEmpty).join(' · '),
                retryAt: retry.retryAt,
                startedAt: retry.startedAt,
                accent: context.status.warning,
                onCancel: () async {
                  if (_isSyncLocked ||
                      actionToken != _conversationActionToken) {
                    return;
                  }
                  await retryCancel();
                },
                onSendNow: widget.onSendRetryNow == null
                    ? null
                    : () async {
                        final lock = _syncInteractionLock();
                        if (lock != null ||
                            actionToken != _conversationActionToken) {
                          return (
                            ok: false,
                            message:
                                lock?.reason ??
                                'Hội thoại đã thay đổi, vui lòng thử lại.',
                          );
                        }
                        return widget.onSendRetryNow!();
                      },
                isMobile: isMobile,
                busyLabel: retry.sending
                    ? 'Đang gửi lại…'
                    : widget.cancellingRetryConversationIds.contains(
                        retry.conversationId,
                      )
                    ? 'Đang hủy lịch…'
                    : null,
              ),
            ),
          )
        : retryDecision != null
        ? Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: _lockInteractiveArea(
              locked: syncLocked,
              child: RetryDecisionCard(
                decision: retryDecision,
                onConfirm: (autoRetry) async {
                  if (_isSyncLocked ||
                      actionToken != _conversationActionToken) {
                    return;
                  }
                  await _confirmRetryDecision(autoRetry);
                },
                onDismiss: () async {
                  if (_isSyncLocked ||
                      actionToken != _conversationActionToken) {
                    return;
                  }
                  await _dismissRetryDecision();
                },
                busy: decisionBusy,
              ),
            ),
          )
        : const SizedBox.shrink();
    final retryAnimDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 260);
    final Widget retrySwitcher = AnimatedSwitcher(
      duration: retryAnimDuration,
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      transitionBuilder: (child, anim) => reduceMotion
          ? child
          : FadeTransition(
              opacity: anim,
              child: SizeTransition(
                sizeFactor: anim,
                alignment: Alignment.topCenter,
                child: child,
              ),
            ),
      child: KeyedSubtree(key: ValueKey(retryPhase), child: retryWidget),
    );
    final Widget retryArea = reduceMotion
        ? retrySwitcher
        : AnimatedSize(
            duration: retryAnimDuration,
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: retrySwitcher,
          );

    final children = <Widget>[
      verificationArea,
      retryArea,
      // Đang đặt lịch: chờ máy chủ trả lời, hiện ngay để người dùng thấy đang xử lý
      if (widget.schedulingInFlight)
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: PendingSendStrip(
            icon: Icons.schedule_send_rounded,
            title: 'Đang đặt lịch hẹn',
            subtitle: '',
            retryAt: DateTime.now(),
            accent: context.scheme.primary,
            onCancel: () async {},
            isMobile: isMobile,
            busyLabel: 'Đang gửi lên máy chủ…',
          ),
        ),
      for (final schedule in schedules)
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: _lockInteractiveArea(
            locked: syncLocked,
            child: PendingSendStrip(
              icon: Icons.schedule_send_rounded,
              title: 'Hẹn gửi lúc ${formatScheduleTime(schedule.runAt)}',
              subtitle: schedule.prompt.replaceAll('\n', ' '),
              retryAt: schedule.runAt,
              startedAt: schedule.createdAt,
              accent: context.scheme.primary,
              onCancel: () async {
                if (_isSyncLocked || actionToken != _conversationActionToken) {
                  return;
                }
                await _cancelSchedule(schedule);
              },
              isMobile: isMobile,
              busyLabel: widget.cancellingScheduleIds.contains(schedule.id)
                  ? 'Đang hủy lịch…'
                  : null,
            ),
          ),
        ),
      if (showInterrupted)
        _buildInterruptedNoticeBanner(context, widget.session!, isMobile),
      if (showGitPushPrompt)
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: _buildGitPushPromptCard(context, gitSync, isMobile),
        ),
      taskPanel,
    ];

    return Padding(
      padding: EdgeInsets.fromLTRB(
        isMobile ? 8 : 16,
        isMobile ? 4 : 6,
        isMobile ? 8 : 16,
        0,
      ),
      child: SizedBox(
        width: double.infinity,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
    );
  }

  /// Bấm Dừng: đổi trạng thái ngay (không chờ máy chủ). Nếu lượt chưa dừng sau 10 giây thì mở lại nút
  /// để người dùng bấm lại (không kẹt ở "Đang dừng…").
  void _requestStopTurn() {
    if (_stopRequested || _isSyncLocked) return;
    final actionToken = _conversationActionToken;
    _applyState(() => _stopRequested = true);
    widget.onStopTurn();
    Future<void>.delayed(const Duration(seconds: 10), () {
      if (mounted &&
          _stopRequested &&
          actionToken == _conversationActionToken) {
        _applyState(() => _stopRequested = false);
      }
    });
  }

  /// Trên mobile, thanh ghim không được chiếm quá ~28% chiều cao màn hình: phần vượt quá
  /// cuộn được, để vùng chat còn lại vẫn đọc được. Desktop không giới hạn.
  Widget _budgetTopPinnedBar(
    BuildContext context,
    bool isMobile,
    bool isTurnRunning,
  ) {
    final bar = _buildTopPinnedGlassBar(context, isMobile, isTurnRunning);
    if (!isMobile) return bar;
    final screenHeight = MediaQuery.sizeOf(context).height;
    final maxHeight = math.max(140.0, math.min(240.0, screenHeight * 0.28));
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: SingleChildScrollView(child: bar),
    );
  }

  /// Đảo chat Liquid Glass nổi căn giữa đáy màn hình (gọn nhẹ kiểu thanh Message của Telegram)
  Widget _buildBottomDockStack(
    BuildContext context,
    bool isMobile,
    bool isTurnRunning,
  ) {
    final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    final bottomSafe = MediaQuery.paddingOf(context).bottom;
    final cornerRadius = isMobile ? 20.0 : 26.0;

    final islandBody = Padding(
      padding: EdgeInsets.fromLTRB(
        isMobile ? 7 : 12,
        isMobile ? 4 : 8,
        isMobile ? 7 : 12,
        isMobile ? 4 : 8,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!(isMobile && keyboardOpen)) ...[
            _buildModelUsageMiddleBar(context, isMobile),
            Divider(
              height: isMobile ? 6 : 10,
              thickness: 0.6,
              color: Theme.of(context).brightness == Brightness.dark
                  ? Colors.white.withValues(alpha: 0.10)
                  : Colors.black.withValues(alpha: 0.08),
            ),
          ],
          _buildAntigravityComposer(context, isMobile, isTurnRunning),
        ],
      ),
    );

    final statusLabel = widget.outgoingStatusLabel?.trim() ?? '';
    // Không bọc thêm Align ở đây vì _DockSizeMeasurer bên ngoài cần đo đúng chiều cao thực tế của đảo nổi.
    return Padding(
      padding: EdgeInsets.fromLTRB(
        isMobile ? 8 : 16,
        0,
        isMobile ? 8 : 16,
        isMobile ? (keyboardOpen ? 6 : math.max(8.0, bottomSafe)) : 14,
      ),
      child: SizedBox(
        width: double.infinity,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (statusLabel.isNotEmpty)
              OutgoingStatusBanner(
                label: statusLabel,
                checking: widget.isCheckingOutgoingStatus,
                onRecheck: widget.onRecheckOutgoingStatus,
              ),
            _buildFloatingSyncLoadingChip(context),
            LiquidGlassPill(
              key: const Key('chat-dock-island'),
              cornerRadius: cornerRadius,
              shadowBlur: 14.0,
              child: islandBody,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildClaudeInteractionBanner(
    BuildContext context,
    PendingClaudeInteraction interaction,
  ) {
    final actionToken = _conversationActionToken;
    return _lockInteractiveArea(
      locked: _isSyncLocked,
      child: InteractionBanner(
        icon: interaction.isPlan
            ? Icons.assignment_outlined
            : Icons.help_outline_rounded,
        title: interaction.isPlan
            ? 'Claude đã trình kế hoạch, chờ bạn duyệt'
            : 'Claude đang chờ bạn trả lời',
        subtitle: interaction.summary,
        actionLabel: interaction.isPlan ? 'Xem & duyệt' : 'Trả lời',
        onAction: () {
          if (_isSyncLocked || actionToken != _conversationActionToken) return;
          _openClaudeInteraction(context, interaction);
        },
      ),
    );
  }

  void _openClaudeInteraction(
    BuildContext context,
    PendingClaudeInteraction interaction,
  ) {
    if (_isSyncLocked) return;
    final respond = widget.onRespondClaudeInteraction;
    if (respond == null) return;
    final actionToken = _conversationActionToken;
    if (interaction.isPlan) {
      showPlanReviewDialog(
        context: context,
        title: 'Kế hoạch từ Claude',
        subtitle: 'Claude chưa thực hiện thay đổi nào cho đến khi bạn duyệt',
        markdown: interaction.plan,
        onDecision: (decision, feedback) async {
          final lock = _syncInteractionLock();
          if (!mounted ||
              lock != null ||
              actionToken != _conversationActionToken) {
            return lock?.reason ?? 'Hội thoại đã thay đổi, vui lòng thử lại.';
          }
          return respond(interaction, const [], decision.name, feedback);
        },
      );
    } else {
      showQuestionDialog(
        context: context,
        questions: interaction.questions,
        onSubmit: (answers) async {
          final lock = _syncInteractionLock();
          if (!mounted ||
              lock != null ||
              actionToken != _conversationActionToken) {
            return lock?.reason ?? 'Hội thoại đã thay đổi, vui lòng thử lại.';
          }
          return respond(interaction, answers, '', '');
        },
      );
    }
  }

  /// [0.3] Cảnh báo tiến trình Agent bị ngắt đột ngột (server restart / cli crash)
  Widget _buildInterruptedNoticeBanner(
    BuildContext context,
    ConversationSession session,
    bool isMobile,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: EdgeInsets.symmetric(
        horizontal: isMobile ? 12 : 14,
        vertical: 8,
      ),
      decoration: BoxDecoration(
        color: context.status.warning.withAlpha(25),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: context.status.warning.withAlpha(120),
          width: 1,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            Icons.warning_amber_rounded,
            size: 18,
            color: context.status.warning,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Tiến trình Agent trước đó đã bị gián đoạn',
                  style: textTheme.labelMedium?.copyWith(
                    fontWeight: FontWeight.bold,
                    color: context.status.warning,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  session.interruptedReason ?? 'Lượt xử lý đã dừng do máy chủ khởi động lại hoặc agy CLI bị ngắt đột ngột. Bạn có thể gửi tin nhắn tiếp theo để tiếp tục bình thường.',
                  style: textTheme.bodySmall?.copyWith(
                    fontSize: 11.5,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// [0.5] GIT PUSH PROMPT CARD — Khung hỏi người dùng có cần push lên remote server sau khi Agent commit xong
  Widget _buildGitPushPromptCard(
    BuildContext context,
    GitSyncStatus gitSync,
    bool isMobile,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Container(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest.withAlpha(220),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: context.status.warning.withAlpha(160),
          width: 1.2,
        ),
      ),
      padding: EdgeInsets.symmetric(
        horizontal: isMobile ? 12 : 16,
        vertical: 10,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          // Row 1: Tiêu đề & nút đóng
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: context.status.warning.withAlpha(35),
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.cloud_upload_outlined,
                  size: 16,
                  color: context.status.warning,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Agent đã commit mã nguồn (${gitSync.aheadCount} commit chưa push)',
                  style: textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.bold,
                    color: colorScheme.onSurface,
                  ),
                ),
              ),
              InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () {
                  _applyState(
                    () => _dismissedGitAheadHash = gitSync.lastCommitHash,
                  );
                },
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(
                    Icons.close_rounded,
                    size: 16,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),

          // Row 2: Chi tiết commit (branch, hash, message, tác giả)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: colorScheme.surface.withAlpha(180),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: colorScheme.outlineVariant.withAlpha(80),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: colorScheme.primaryContainer.withAlpha(120),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.alt_route_rounded,
                            size: 11,
                            color: colorScheme.primary,
                          ),
                          const SizedBox(width: 3),
                          Text(
                            gitSync.branch.isNotEmpty ? gitSync.branch : 'main',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.bold,
                              color: colorScheme.primary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      gitSync.lastCommitHash.isNotEmpty
                          ? gitSync.lastCommitHash.substring(
                              0,
                              math.min(7, gitSync.lastCommitHash.length),
                            )
                          : '',
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (gitSync.lastCommitAuthor.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      Text(
                        '• ${gitSync.lastCommitAuthor}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.bodySmall?.copyWith(fontSize: 11),
                      ),
                    ],
                  ],
                ),
                if (gitSync.lastCommitMessage.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    gitSync.lastCommitMessage,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.bodySmall?.copyWith(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: colorScheme.onSurface,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 8),

          // Row 3: Action Buttons
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  visualDensity: VisualDensity.compact,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                icon: const Icon(Icons.close_rounded, size: 14),
                label: const Text('Bỏ qua', style: TextStyle(fontSize: 12)),
                onPressed: () {
                  _applyState(
                    () => _dismissedGitAheadHash = gitSync.lastCommitHash,
                  );
                },
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: context.status.success,
                  foregroundColor: context.scheme.onPrimary,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  visualDensity: VisualDensity.compact,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                icon: _isPushingGit
                    ? SizedBox(
                        width: 13,
                        height: 13,
                        child: ThrottledSpinner(
                          strokeWidth: 2,
                          color: context.scheme.onPrimary,
                        ),
                      )
                    : const Icon(Icons.cloud_upload_rounded, size: 14),
                label: Text(
                  _isPushingGit ? 'Đang push...' : 'Push lên Server',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                onPressed: (_isPushingGit || _isSyncLocked)
                    ? null
                    : () async {
                        if (_isSyncLocked) return;
                        final actionToken = _conversationActionToken;
                        _applyState(() => _isPushingGit = true);
                        try {
                          final res = await widget.onGitPush?.call(
                            gitSync.projectPath,
                            gitSync.branch,
                          );
                          if (!context.mounted ||
                              actionToken != _conversationActionToken) {
                            return;
                          }
                          if (res != null && res.ok) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Row(
                                  children: [
                                    Icon(
                                      Icons.check_circle_rounded,
                                      color: context.scheme.onPrimary,
                                      size: 18,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        res.message.isNotEmpty ? res.message : 'Đã push thành công lên máy chủ từ xa!',
                                      ),
                                    ),
                                  ],
                                ),
                                backgroundColor: context.status.success,
                                behavior: SnackBarBehavior.floating,
                              ),
                            );
                            _applyState(
                              () => _dismissedGitAheadHash =
                                  gitSync.lastCommitHash,
                            );
                          } else {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  res?.message ??
                                      'Lỗi khi push git lên remote server',
                                ),
                                backgroundColor: Theme.of(context)
                                    .colorScheme
                                    .error,
                                behavior: SnackBarBehavior.floating,
                              ),
                            );
                          }
                        } catch (e) {
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text('Lỗi: $e'),
                                backgroundColor: Theme.of(context)
                                    .colorScheme
                                    .error,
                                behavior: SnackBarBehavior.floating,
                              ),
                            );
                          }
                        } finally {
                          if (mounted) {
                            _applyState(() => _isPushingGit = false);
                          }
                        }
                      },
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPlanBanner(BuildContext context, PlanArtifactInfo plan) {
    final actionToken = _conversationActionToken;
    return _lockInteractiveArea(
      locked: _isSyncLocked,
      child: InteractionBanner(
        icon: Icons.assignment_outlined,
        title: 'Agent đã trình kế hoạch, chờ bạn duyệt',
        subtitle: plan.fileName,
        actionLabel: 'Xem & duyệt',
        onAction: () {
          if (_isSyncLocked || actionToken != _conversationActionToken) return;
          showPlanReviewDialog(
            context: context,
            title: plan.fileName,
            subtitle: plan.summary,
            markdown: plan.content,
            onDecision: (decision, feedback) async {
              final lock = _syncInteractionLock();
              if (!mounted ||
                  lock != null ||
                  actionToken != _conversationActionToken) {
                return lock?.reason ??
                    'Hội thoại đã thay đổi, vui lòng thử lại.';
              }
              switch (decision) {
                case PlanDecision.approve:
                  widget.onApprovePlan?.call(plan);
                case PlanDecision.cancel:
                  widget.onCancelPlan?.call(plan);
                case PlanDecision.feedback:
                  widget.onRejectPlan?.call(plan, feedback);
              }
              return null;
            },
          );
        },
      ),
    );
  }
}
