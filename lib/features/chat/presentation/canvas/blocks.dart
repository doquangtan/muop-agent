part of '../chat_canvas_view.dart';

extension _CanvasExtBlocks on _ChatCanvasViewState {
  Widget _buildFlatBlockItem(
    BuildContext context,
    _ChatFlatBlock block, {
    required bool isMobile,
  }) {
    switch (block.kind) {
      case _ChatBlockKind.turnSpacing:
        return SizedBox(height: isMobile ? 14 : 20);

      case _ChatBlockKind.liveStreaming:
        // Dùng stream hiện tại, không dùng bản chụp lưu trong block (có thể đã cũ)
        final current = widget.activeStream;
        final liveNow =
            (current != null &&
                current.conversationId == block.stream!.conversationId)
            ? current
            : block.stream!;
        return _buildStandaloneLiveCard(context, liveNow);

      case _ChatBlockKind.outgoingBubble:
        final message = block.outgoing!;
        final actionToken = _conversationActionToken;
        return OutgoingMessageBubble(
          key: ValueKey('outgoing_${message.id}'),
          message: message,
          isMobile: isMobile,
          onRetry: () {
            if (_isComposerLocked || actionToken != _conversationActionToken) {
              return;
            }
            widget.onRetryOutgoing?.call(message);
          },
          onCancel: () {
            if (_isSyncLocked || actionToken != _conversationActionToken) {
              return;
            }
            widget.onCancelOutgoing?.call(message);
          },
        );

      case _ChatBlockKind.userPromptBubble:
        final userStep = block.turn!.userStep!;
        final turnIndex = block.turn!.turnIndex;
        final isExpanded = _expandedPromptTurns.contains(turnIndex);
        final promptContent = userStep.content;
        final chatTheme = context.chatTheme;

        return Padding(
          padding: const EdgeInsets.only(top: 8, bottom: 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisSize: MainAxisSize.min,
            children: [
              Align(
                alignment: Alignment.centerRight,
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: isMobile ? 320 : 660),
                  // Content Layer: dùng bề mặt đục/gradient nhẹ theo theme widget User, tránh hiệu ứng nặng trong ListView
                  child: Container(
                    key: const Key('chat-user-bubble'),
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: chatTheme.userBubbleGradient,
                      ),
                      borderRadius: const BorderRadius.only(
                        topLeft: Radius.circular(18),
                        topRight: Radius.circular(18),
                        bottomLeft: Radius.circular(18),
                        bottomRight: Radius.circular(4),
                      ),
                      border: Border.all(
                        color: chatTheme.userBubbleBorder,
                        width: 0.85,
                      ),
                    ),
                    padding: EdgeInsets.symmetric(
                      horizontal: isMobile ? 14 : 18,
                      vertical: isMobile ? 10 : 12,
                    ),
                    child: LayoutBuilder(
                      builder: (context, boxConstraints) {
                        final textStyle = TextStyle(
                          fontSize: isMobile ? 13.5 : 14,
                          height: 1.45,
                          color: chatTheme.userBubbleText,
                          fontWeight: FontWeight.w500,
                        );

                        final textDirection = Directionality.of(context);
                        final cacheKey = Object.hash(
                          promptContent,
                          boxConstraints.maxWidth.round(),
                          isMobile,
                          textDirection,
                        );
                        var layout = _promptLayoutCache[cacheKey];
                        if (layout == null) {
                          final textSpan = TextSpan(
                            text: promptContent,
                            style: textStyle,
                          );
                          final textPainter = TextPainter(
                            text: textSpan,
                            maxLines: 5,
                            textDirection: textDirection,
                          )..layout(maxWidth: boxConstraints.maxWidth);
                          final exceedsFiveLines =
                              textPainter.didExceedMaxLines;
                          if (!exceedsFiveLines) {
                            layout = _CollapsedPromptLayout(
                              exceedsFiveLines: false,
                              hiddenLines: 0,
                              collapsedText: promptContent,
                            );
                          } else {
                            final fullPainter = TextPainter(
                              text: textSpan,
                              textDirection: textDirection,
                            )..layout(maxWidth: boxConstraints.maxWidth);
                            final totalLines = fullPainter
                                .computeLineMetrics()
                                .length;
                            final hiddenPromptLines = math.max(
                              0,
                              totalLines - 5,
                            );
                            layout = _CollapsedPromptLayout(
                              exceedsFiveLines: true,
                              hiddenLines: hiddenPromptLines,
                              collapsedText: textFromVisualLine(
                                fullPainter,
                                promptContent,
                                hiddenPromptLines,
                              ),
                            );
                          }
                          if (_promptLayoutCache.length > 200) {
                            _promptLayoutCache.clear();
                          }
                          _promptLayoutCache[cacheKey] = layout;
                        }
                        final exceedsFiveLines = layout.exceedsFiveLines;
                        final hiddenPromptLines = layout.hiddenLines;
                        final collapsedPrompt = layout.collapsedText;

                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            // Nút xem toàn bộ nằm trên cùng, căn phải (không dùng Align để bong bóng ôm gọn nội dung)
                            if (exceedsFiveLines) ...[
                              InkWell(
                                onTap: () {
                                  _applyState(() {
                                    if (isExpanded) {
                                      _expandedPromptTurns.remove(turnIndex);
                                    } else {
                                      _expandedPromptTurns.add(turnIndex);
                                    }
                                  });
                                },
                                borderRadius: BorderRadius.circular(4),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 3,
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        isExpanded
                                            ? 'Thu gọn'
                                            : 'Xem toàn bộ ($hiddenPromptLines dòng ẩn)',
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: chatTheme.userBubbleLink,
                                        ),
                                      ),
                                      const SizedBox(width: 2),
                                      Icon(
                                        isExpanded
                                            ? Icons.unfold_less_rounded
                                            : Icons.unfold_more_rounded,
                                        size: 16,
                                        color: chatTheme.userBubbleLink,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              const SizedBox(height: 4),
                            ],
                            if (userStep.imageUrls.isNotEmpty) ...[
                              ChatImageThumbs(
                                key: ValueKey('user_images_$turnIndex'),
                                urls: userStep.imageUrls,
                                baseUrl: widget.serverBaseUrl,
                              ),
                              const SizedBox(height: 8),
                            ] else if (userStep.imageCount > 0) ...[
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.image_outlined,
                                    size: 14,
                                    color: chatTheme.userBubbleText.withValues(
                                      alpha: 0.78,
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    '${userStep.imageCount} ảnh đính kèm',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: chatTheme.userBubbleText
                                          .withValues(alpha: 0.78),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                            ],
                            if (userStep.fileNames.isNotEmpty) ...[
                              ChatFileChips.names(
                                key: ValueKey('user_files_$turnIndex'),
                                fileNames: userStep.fileNames,
                                alignEnd: true,
                                onUserBubble: true,
                              ),
                              const SizedBox(height: 8),
                            ],
                            // Thu gọn: hiện 5 dòng cuối; mở rộng: toàn bộ nội dung
                            Text(
                              (isExpanded || !exceedsFiveLines)
                                  ? promptContent
                                  : collapsedPrompt,
                              textAlign: TextAlign.left,
                              style: textStyle,
                            ),
                            const SizedBox(height: 8),
                            Wrap(
                              alignment: WrapAlignment.end,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              spacing: 6,
                              runSpacing: 6,
                              children: [
                                if (userStep.hiddenPmContext.isNotEmpty)
                                  _buildDeltaPromptChip(
                                    context,
                                    hiddenContext: userStep.hiddenPmContext,
                                    turnIndex: turnIndex,
                                    isMobile: isMobile,
                                  ),
                                TokenPairChips(
                                  size: isMobile
                                      ? ChatChipSize.mobile
                                      : ChatChipSize.regular,
                                  key: ValueKey('user-tokens-$turnIndex'),
                                  inputKey: ValueKey(
                                    'user-input-token-$turnIndex',
                                  ),
                                  outputKey: ValueKey(
                                    'user-output-token-$turnIndex',
                                  ),
                                  inputTokens: userStep.inputTokens > 0
                                      ? userStep.inputTokens
                                      : estimatePromptTokens(promptContent),
                                  outputTokens: userStep.outputTokens,
                                  tooltipPrefix: 'Tin người dùng',
                                  inputColor: chatTheme.userBubbleText
                                      .withValues(alpha: 0.86),
                                  outputColor: chatTheme.userBubbleText
                                      .withValues(alpha: 0.86),
                                  textColor: chatTheme.userBubbleText,
                                  backgroundColor: chatTheme.userBubbleText
                                      .withValues(alpha: 0.08),
                                  borderColor: chatTheme.userBubbleText
                                      .withValues(alpha: 0.22),
                                ),
                              ],
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
              ),
              _buildShareButton(context, userStep.stepIndex),
            ],
          ),
        );

      case _ChatBlockKind.aiTurnCard:
        final turn = block.turn!;
        // Block chỉ đánh dấu vị trí, luôn đọc token mới nhất từ widget.
        final liveStream = block.stream == null ? null : widget.activeStream;
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: _buildAiTurnCard(
            context,
            turn,
            isMobile: isMobile,
            isLastTurn: block.isLastTurn,
            waitingForNewTurn: block.waitingForNewTurn,
            liveStream: liveStream,
          ),
        );

      case _ChatBlockKind.loadMoreBanner:
        return _buildLoadMoreOlderTurnsBanner(
          context,
          remainingCount: block.remainingCount,
          loadedCount: block.loadedCount,
          totalCount: block.totalTurnsCount,
        );
    }
  }

  /// Khi lượt PM đang chạy live, trộn các bước văn bản (`PLANNER_RESPONSE`) và dòng sự kiện
  /// `PM_EVENT` theo đúng thứ tự xuất hiện ngay trong phần live text (trên banner kế hoạch).
  /// Khi live text kết thúc (`liveStream == null`), hàm này không được gọi nên các dòng sự kiện ẩn đi.
  List<Widget> _buildLiveTextWithPmEvents(
    BuildContext context,
    _ChatTurnGroup turn, {
    required String liveText,
    required bool isExpanded,
    required bool isMobile,
  }) {
    final textTheme = Theme.of(context).textTheme;
    final lastPmIdx = turn.agentSteps.lastIndexWhere(
      (s) => s.type == 'PM_EVENT',
    );
    final liveTrimmed = liveText.trim();
    final items = <Widget>[];
    String lastRenderedText = '';

    for (var i = 0; i < turn.agentSteps.length; i++) {
      final step = turn.agentSteps[i];
      if (step.type == 'PM_EVENT') {
        items.add(
          Padding(
            key: ValueKey('pm-event-step-${step.stepIndex}'),
            padding: const EdgeInsets.only(bottom: 6),
            child: PmEventRow(
              stepContent: step.content,
              stepIndex: step.stepIndex,
              timestamp: step.createdAt,
            ),
          ),
        );
        continue;
      }
      if (step.type != 'PLANNER_RESPONSE') continue;
      final stepTrimmed = step.content.trim();
      if (stepTrimmed.isEmpty) continue;
      if (i > lastPmIdx &&
          liveTrimmed.isNotEmpty &&
          (liveTrimmed == stepTrimmed || liveTrimmed.startsWith(stepTrimmed))) {
        continue;
      }
      items.add(
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: _buildResponseSegmentsColumn(
            context,
            stepTrimmed,
            turnIndex: turn.turnIndex,
            isExpanded: true,
            isMobile: isMobile,
          ),
        ),
      );
      lastRenderedText = stepTrimmed;
    }

    if (liveTrimmed.isNotEmpty && liveTrimmed != lastRenderedText) {
      final liveLines = liveText.trimRight().split('\n');
      final canCollapseLive =
          liveLines.length > _ChatCanvasViewState._collapsedTailLines;
      final hiddenLiveLines = canCollapseLive
          ? liveLines.length - _ChatCanvasViewState._collapsedTailLines
          : 0;
      if (canCollapseLive) {
        items.add(
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: () {
                _applyState(() {
                  if (isExpanded) {
                    _expandedResponseTurns.remove(turn.turnIndex);
                  } else {
                    _expandedResponseTurns.add(turn.turnIndex);
                  }
                });
              },
              icon: Icon(
                isExpanded
                    ? Icons.unfold_less_rounded
                    : Icons.unfold_more_rounded,
                size: 16,
              ),
              label: Text(
                isExpanded
                    ? 'Thu gọn'
                    : 'Xem toàn bộ ($hiddenLiveLines dòng ẩn)',
                style: textTheme.labelSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
        );
        items.add(const SizedBox(height: 4));
      }
      items.add(
        _AiResponseTypewriter(
          text: liveText,
          builder: (ctx, visibleText) => _buildResponseSegmentsColumn(
            ctx,
            canCollapseLive && !isExpanded
                ? _lastLinesOf(
                    visibleText,
                    _ChatCanvasViewState._collapsedTailLines,
                  )
                : visibleText.trimRight(),
            turnIndex: turn.turnIndex,
            isExpanded: isExpanded,
            isMobile: isMobile,
          ),
        ),
      );
    }

    return items;
  }

  /// Thẻ AI đứng riêng khi stream đang chạy nhưng chưa gắn được vào lượt nào trong session
  Widget _buildStandaloneLiveCard(
    BuildContext context,
    ChatTurnStreamState stream,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final isMobile = MediaQuery.sizeOf(context).width < 760;
    final lastStep = widget.session?.steps.isNotEmpty == true
        ? widget.session!.steps.last
        : null;

    return Padding(
      padding: const EdgeInsets.only(bottom: 20),
      child: _buildAiCardShell(
        colorScheme: colorScheme,
        isMobile: isMobile,
        children: [
          if (stream.streamingText.trim().isNotEmpty) ...[
            _AiResponseTypewriter(
              text: stream.streamingText,
              builder: (ctx, visibleText) => _buildResponseSegmentsColumn(
                ctx,
                _lastLinesOf(
                  visibleText,
                  _ChatCanvasViewState._collapsedTailLines,
                ),
                turnIndex: -1,
                isExpanded: true,
                isMobile: isMobile,
              ),
            ),
            const SizedBox(height: 8),
          ],
          if (stream.isRunning)
            _buildRunningStatusRow(
              colorScheme,
              textTheme,
              _liveRunningTitle(stream, lastStep?.vietnameseTitle),
            ),
          if (stream.error.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              stream.error,
              style: textTheme.bodySmall?.copyWith(color: context.scheme.error),
            ),
            if (stream.verificationUrl.isNotEmpty) ...[
              const SizedBox(height: 8),
              FilledButton.tonalIcon(
                key: const Key('stream-verification-open-url'),
                onPressed: () async {
                  final uri = Uri.tryParse(stream.verificationUrl);
                  final ok =
                      uri != null &&
                      await launchUrl(
                        uri,
                        mode: LaunchMode.externalApplication,
                      );
                  if (!ok && context.mounted) {
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                      const SnackBar(
                        content: Text(
                          'Không mở được trình duyệt. Hãy sao chép link ở thanh thông báo phía trên.',
                        ),
                      ),
                    );
                  }
                },
                icon: const Icon(Icons.open_in_new_rounded, size: 16),
                label: const Text('Mở link xác minh'),
              ),
            ],
          ],
        ],
      ),
    );
  }

  /// Khung chung của thẻ phản hồi AI: căn trái, bề rộng tối đa bằng bong bóng user
  /// (nên khoảng cách bên phải của thẻ AI bằng khoảng cách bên trái của bong bóng user)
  Widget _buildAiCardShell({
    required ColorScheme colorScheme,
    required bool isMobile,
    required List<Widget> children,
  }) {
    final chatTheme = context.chatTheme;
    return Align(
      alignment: Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: isMobile ? 320 : 660),
        // Content Layer: không dùng hiệu ứng nặng (blur, saveLayer) trên từng thẻ trong ListView để cuộn mượt 60/120fps
        child: Container(
          key: const Key('chat-ai-card'),
          decoration: BoxDecoration(
            color: chatTheme.aiBubbleBackground,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: chatTheme.aiBubbleBorder, width: 0.85),
          ),
          padding: EdgeInsets.fromLTRB(
            isMobile ? 12 : 16,
            10,
            isMobile ? 12 : 16,
            12,
          ),
          child: DefaultTextStyle.merge(
            style: TextStyle(color: chatTheme.aiBubbleText),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: children,
            ),
          ),
        ),
      ),
    );
  }

  /// Dòng trạng thái khi lượt đang chạy: chỉ có spinner nhỏ và tiêu đề, không có khung
  /// Tiêu đề dòng đang chạy. Khi đang ở block thinking và CLI báo số token suy nghĩ
  /// (Claude 5.x không gửi chữ thinking) thì hiện số token thay cho tên bước cuối.
  String _liveRunningTitle(ChatTurnStreamState stream, String? lastStepTitle) {
    if (stream.activeStepType == 'thinking' && stream.thinkingTokens > 0) {
      final tokens = _ChatCanvasViewState._formatTokensShort(
        stream.thinkingTokens,
      );
      return 'Đang suy nghĩ… ~$tokens token';
    }
    if (stream.activeStepType == 'background_wait') {
      // Lượt đã xong nhưng còn tác vụ nền: model sẽ tự trả lời tiếp khi tác vụ xong
      final tasks = stream.backgroundTasks;
      if (tasks.isEmpty) return 'Đang chờ tác vụ nền…';
      // Lần đánh thức đã hẹn (ScheduleWakeup) có id bắt đầu bằng `wakeup:`: model tự trả lời đúng giờ đó
      final real = tasks.where((t) => !t.id.startsWith('wakeup:')).toList();
      if (real.isEmpty) {
        final wake = tasks.first.description.trim();
        return wake.isEmpty
            ? 'Đang chờ đến giờ đánh thức…'
            : 'Đang chờ · $wake';
      }
      final first = real.first.description.trim();
      final label = first.isEmpty
          ? 'Đang chờ tác vụ nền'
          : 'Đang chờ tác vụ nền: $first';
      return tasks.length > 1 ? '$label (+${tasks.length - 1})' : label;
    }
    return lastStepTitle ?? 'Đang xử lý...';
  }

  Widget _buildRunningStatusRow(
    ColorScheme colorScheme,
    TextTheme textTheme,
    String title,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          SizedBox(
            width: 13,
            height: 13,
            child: ThrottledSpinner(strokeWidth: 2, color: colorScheme.primary),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              title,
              style: textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildResponseSegmentsColumn(
    BuildContext context,
    String text, {
    required int turnIndex,
    required bool isExpanded,
    required bool isMobile,
  }) {
    final chatTheme = context.chatTheme;
    final content = AppMarkdownView(
      data: text,
      isMobile: isMobile,
      fitContent: true,
      textColor: chatTheme.aiBubbleText,
      onLinkTap: (url, label) => _handleLinkTap(url, label),
      canRunCode: isRunnableShellBlock,
      isRunLocked: _isSyncLocked,
      onRunCode: (command) => showRunCommandDialog(
        context,
        serverAddress: widget.serverBaseUrl,
        command: command,
        workingDirectory: _resolveRunWorkingDirectory(),
      ),
    );
    if (isExpanded) return content;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: () => _applyState(() => _expandedResponseTurns.add(turnIndex)),
      child: content,
    );
  }

  /// Thẻ phản hồi AI của một lượt:
  /// - Nội dung phản hồi căn trái (đang stream thì lấy nội dung live)
  /// - Thinking đang chạy nằm bên trong thẻ
  /// - Hàng chip thao tác, sơ đồ, tệp thay đổi và token ở dưới cùng
  Widget _buildAiTurnCard(
    BuildContext context,
    _ChatTurnGroup turn, {
    required bool isMobile,
    required bool isLastTurn,
    required bool waitingForNewTurn,
    required ChatTurnStreamState? liveStream,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final liveText = liveStream?.streamingText ?? '';
    final hasLivePmEvents =
        liveStream != null && turn.agentSteps.any((s) => s.type == 'PM_EVENT');
    final responseText = liveText.trim().isNotEmpty
        ? liveText
        : turn.finalAgentResponse;
    final hasActions = turn.actions.isNotEmpty;
    // Sub-agent được gọi trong lượt này (kể cả các lượt trước được xem lại): chip Agent map ở cùng hàng actions
    final turnSpanOfTurn = turnSpan(
      agentSteps: turn.agentSteps,
      userStep: turn.userStep,
      nextStart: turn.nextTurnStart,
    );
    final turnLaneCount = lanesForTurn(
      widget.session?.subagentLanes ?? const [],
      turnSpanOfTurn,
    ).length;
    final hasAgentMap = turnLaneCount > 0 && widget.onOpenTurnAgentMap != null;
    final checklistSteps = turn.latestChecklistSteps;
    final isSessionRunning = widget.session?.status == AgentStatus.running;
    final isTurnActive =
        isLastTurn &&
        !waitingForNewTurn &&
        (liveStream != null || isSessionRunning);
    final lastStep = turn.agentSteps.isNotEmpty ? turn.agentSteps.last : null;

    final allLines = responseText.trimRight().split('\n');
    final canCollapse =
        responseText.isNotEmpty &&
        allLines.length > _ChatCanvasViewState._collapsedTailLines;
    final isExpanded = _expandedResponseTurns.contains(turn.turnIndex);
    final hiddenLines = canCollapse
        ? allLines.length - _ChatCanvasViewState._collapsedTailLines
        : 0;
    AgentStep? responseStep;
    for (final step in turn.agentSteps.reversed) {
      if (step.model.isNotEmpty) {
        responseStep = step;
        break;
      }
    }
    final responseModel =
        responseStep?.model ??
        (liveText.isNotEmpty ? liveStream?.model ?? '' : '');
    final responseProvider =
        responseStep?.provider ??
        (liveText.isNotEmpty ? liveStream?.provider ?? '' : '');
    final isOpencodeResponse =
        responseProvider == kOpencodeProvider ||
        isOpencodeModelId(responseModel);
    final responseModelLabel = _formatResponseModel(
      responseModel,
      responseStep?.modelEffort ?? '',
      provider: responseProvider,
    );
    // Thời gian phản hồi chỉ hiện khi lượt đã xong. Không suy ra từ status bước: agy giữ bước
    // GENERIC ở RUNNING vĩnh viễn trong transcript (lệnh nền, bước đã xong nhưng không ghi DONE),
    // nên dùng trạng thái thật của lượt (lượt cuối đang stream hoặc session đang chạy).
    final responseEnd = isTurnActive
        ? null
        : turnResponseEnd(
            turn.agentSteps
                .where((s) => s.type != 'USER_INPUT')
                .map((s) => s.createdAt),
          );
    final responseDuration = responseEnd == null
        ? null
        : turnResponseDuration(
            start: turn.userStep?.createdAt,
            stepTimes: [responseEnd],
          );
    // Nhãn phụ: thời lượng và thời điểm tạo phản hồi, ví dụ "6 phút 54 giây - 26/12/19 14:31:05"
    final responseMeta = [
      if (responseDuration != null) formatTurnDuration(responseDuration),
      if (responseEnd != null) formatResponseTimestamp(responseEnd),
    ].join(' - ');

    final card = _buildAiCardShell(
      colorScheme: colorScheme,
      isMobile: isMobile,
      children: [
        // Ảnh agent tạo trong lượt (ví dụ ảnh chụp màn hình) hiện ở đầu thẻ, như ảnh người dùng gửi
        if (turn.responseImageUrls.isNotEmpty) ...[
          ChatImageThumbs(
            key: ValueKey('ai_images_${turn.turnIndex}'),
            urls: turn.responseImageUrls,
            baseUrl: widget.serverBaseUrl,
            alignEnd: false,
          ),
          const SizedBox(height: 10),
        ],
        // Khi đang live stream thường, bổ sung nội dung trước câu hỏi (kế hoạch...) nếu liveText chưa chứa.
        // Khi stream kết thúc hoặc có PM event live, nội dung này đã được ghép đúng thứ tự thời gian.
        if (!hasLivePmEvents && liveText.trim().isNotEmpty)
          for (final step in turn.questionResponseSteps)
            if (!liveText.contains(step.content.trim())) ...[
              _buildResponseSegmentsColumn(
                context,
                step.content.trimRight(),
                turnIndex: turn.turnIndex,
                isExpanded: true,
                isMobile: isMobile,
              ),
              const SizedBox(height: 10),
            ],
        if (hasLivePmEvents)
          ..._buildLiveTextWithPmEvents(
            context,
            turn,
            liveText: liveText,
            isExpanded: isExpanded,
            isMobile: isMobile,
          )
        else ...[
          if (canCollapse)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () {
                  _applyState(() {
                    if (isExpanded) {
                      _expandedResponseTurns.remove(turn.turnIndex);
                    } else {
                      _expandedResponseTurns.add(turn.turnIndex);
                    }
                  });
                },
                icon: Icon(
                  isExpanded
                      ? Icons.unfold_less_rounded
                      : Icons.unfold_more_rounded,
                  size: 16,
                ),
                label: Text(
                  isExpanded ? 'Thu gọn' : 'Xem toàn bộ ($hiddenLines dòng ẩn)',
                  style: textTheme.labelSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
          if (canCollapse) const SizedBox(height: 4),
          if (responseText.isNotEmpty)
            _AiResponseTypewriter(
              text: responseText,
              builder: (ctx, visibleText) => _buildResponseSegmentsColumn(
                ctx,
                canCollapse && !isExpanded
                    ? _lastLinesOf(
                        visibleText,
                        _ChatCanvasViewState._collapsedTailLines,
                      )
                    : visibleText.trimRight(),
                turnIndex: turn.turnIndex,
                isExpanded: isExpanded,
                isMobile: isMobile,
              ),
            ),
        ],
        // Banner kế hoạch (agy, Claude, PM) nằm trong bong bóng lượt trả lời này
        ..._planBannersOfTurn(context, turn, isLastTurn: isLastTurn),
        // Lượt phản hồi cuối cùng của AI là dạng hỏi (agy hoặc Claude): luôn render bộ câu hỏi,
        // không kiểm tra điều kiện luồng stream hay cờ awaitingAnswer. Điều kiện luồng stream chỉ
        // kiểm tra khi người dùng gửi đáp án (nếu luồng đã dừng thì gửi như một lượt chat mới).
        // Yêu cầu quyền dùng tool / duyệt kế hoạch đang chờ người dùng (Claude `can_use_tool`): thẻ cho phép /
        // từ chối. Không gate bằng `liveStream` (chỉ có khi stream đang chạy): lượt đã trình kế hoạch thì stream
        // đã dừng ở trạng thái xong nhưng yêu cầu duyệt vẫn được giữ trên stream.
        if (isLastTurn &&
            widget.activeStream?.permissionRequest?.isPlan == true &&
            widget.onAnswerPlan != null) ...[
          const SizedBox(height: 10),
          () {
            final request = widget.activeStream!.permissionRequest!;
            final actionToken = _conversationActionToken;
            return _lockInteractiveArea(
              locked: _isSyncLocked,
              child: PlanPermissionCard(
                key: ValueKey('plan_${request.requestId}'),
                request: request,
                onDecision: (decision, feedback) async {
                  final lock = _syncInteractionLock();
                  if (!mounted ||
                      lock != null ||
                      actionToken != _conversationActionToken) {
                    return lock?.reason ??
                        'Hội thoại đã thay đổi, vui lòng thử lại.';
                  }
                  return widget.onAnswerPlan!(
                    request.requestId,
                    decision,
                    feedback,
                  );
                },
              ),
            );
          }(),
        ] else if (isLastTurn &&
            widget.activeStream?.permissionRequest != null &&
            widget.onAnswerPermission != null) ...[
          const SizedBox(height: 10),
          () {
            final request = widget.activeStream!.permissionRequest!;
            final actionToken = _conversationActionToken;
            return _lockInteractiveArea(
              locked: _isSyncLocked,
              child: PermissionRequestCard(
                key: ValueKey('perm_${request.requestId}'),
                request: request,
                onAnswer: (allow) async {
                  final lock = _syncInteractionLock();
                  if (!mounted ||
                      lock != null ||
                      actionToken != _conversationActionToken) {
                    return lock?.reason ??
                        'Hội thoại đã thay đổi, vui lòng thử lại.';
                  }
                  return widget.onAnswerPermission!(request.requestId, allow);
                },
              ),
            );
          }(),
        ],
        if (isLastTurn && turn.pendingAskQuestions.isNotEmpty) ...[
          const SizedBox(height: 10),
          () {
            final actionToken = _conversationActionToken;
            return _lockInteractiveArea(
              locked: _isComposerLocked,
              child: _AskQuestionCard(
                key: ValueKey(
                  'ask_${turn.turnIndex}_${turn.pendingAskQuestions.map((q) => q.question).join('|')}',
                ),
                questions: turn.pendingAskQuestions,
                busy:
                    widget.isSending ||
                    visibleOutgoing(
                      widget.outgoingMessages,
                      widget.session?.steps ?? const <AgentStep>[],
                      DateTime.now(),
                      turnRunning: _isConversationTurnRunning,
                    ).any((m) => m.status != OutgoingStatus.failed),
                onSubmit: (text) {
                  if (_isComposerLocked ||
                      actionToken != _conversationActionToken) {
                    return;
                  }
                  widget.onSendMessage(text, const []);
                },
              ),
            );
          }(),
        ],
        if (liveStream != null) ...[
          const SizedBox(height: 8),
          _buildRunningStatusRow(
            colorScheme,
            textTheme,
            _liveRunningTitle(liveStream, lastStep?.vietnameseTitle),
          ),
        ] else if (isTurnActive && responseText.isEmpty)
          _buildRunningStatusRow(
            colorScheme,
            textTheme,
            lastStep?.vietnameseTitle ?? 'Đang xử lý...',
          ),
        if (checklistSteps.isNotEmpty) ...[
          const SizedBox(height: 10),
          _UpdateStepsChecklistCard(
            key: ValueKey('chat-turn-checklist-${turn.turnIndex}'),
            steps: checklistSteps,
            isTurnActive: isTurnActive,
          ),
        ],
        () {
          final pmPlans = _pmPlanChipsOfTurn(turn);
          final hasTokens =
              turn.totalInputTokens > 0 || turn.totalOutputTokens > 0;
          if (!hasActions &&
              !hasAgentMap &&
              pmPlans.isEmpty &&
              turn.groupedFiles.isEmpty &&
              !hasTokens) {
            return const SizedBox.shrink();
          }
          final size = isMobile ? ChatChipSize.mobile : ChatChipSize.regular;
          return Padding(
            padding: EdgeInsets.only(top: isMobile ? 6 : 10),
            child: Wrap(
              spacing: size.spacing,
              runSpacing: size.runSpacing,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (hasActions)
                  ChatChip(
                    size: size,
                    icon: Icons.build_circle_outlined,
                    label: turnActionsLabel(turn.actions.length),
                    onTap: () => _showActionsDialog(context, turn),
                  ),
                if (hasAgentMap)
                  ChatChip(
                    key: Key('chat-turn-agent-map-${turn.turnIndex}'),
                    size: size,
                    icon: Icons.hub_outlined,
                    label: 'Agent map · $turnLaneCount',
                    onTap: () =>
                        widget.onOpenTurnAgentMap?.call(turnSpanOfTurn),
                  ),
                for (final plan in pmPlans)
                  _buildPmPlanChip(context, plan, size),
                if (turn.groupedFiles.isNotEmpty)
                  ChatChip(
                    size: size,
                    icon: Icons.description_outlined,
                    label: '${turn.groupedFiles.length} tệp thay đổi',
                    onTap: () => _showFilesChangedDialog(context, turn),
                  ),
                if (hasTokens)
                  TokenPairChips(
                    key: ValueKey('ai-tokens-${turn.turnIndex}'),
                    inputKey: ValueKey('ai-input-token-${turn.turnIndex}'),
                    outputKey: ValueKey('ai-output-token-${turn.turnIndex}'),
                    inputTokens: turn.totalInputTokens,
                    outputTokens: turn.totalOutputTokens,
                    cacheTokens: turn.totalCacheTokens,
                    tooltipPrefix: 'Phản hồi AI',
                    size: size,
                  ),
              ],
            ),
          );
        }(),
      ],
    );
    final shareFrom = turn.agentSteps.isNotEmpty
        ? turn.agentSteps.first.stepIndex
        : turn.userStep?.stepIndex;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        card,
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (responseModel.isNotEmpty)
              Flexible(
                child: Padding(
                  padding: const EdgeInsets.only(top: 4, left: 4),
                  child: Tooltip(
                    message: isCodexModelId(responseModel)
                        ? responseModelLabel
                        : isOpencodeResponse
                        ? (isOpencodeModelId(responseModel)
                              ? responseModel
                              : '$kOpencodeModelPrefix$responseModel')
                        : responseModel,
                    child: Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (isOpencodeResponse) ...[
                          Padding(
                            padding: const EdgeInsets.only(right: 4),
                            child: OpencodeBrandIcon(
                              size: 11,
                              color: colorScheme.tertiary,
                            ),
                          ),
                          Text(
                            'opencode · ',
                            style: textTheme.labelSmall?.copyWith(
                              color: colorScheme.tertiary,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                        Text(
                          responseModelLabel,
                          style: textTheme.labelSmall?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (responseMeta.isNotEmpty) ...[
                          Text(
                            ' - $responseMeta',
                            key: ValueKey('response_meta_${turn.turnIndex}'),
                            style: textTheme.labelSmall?.copyWith(
                              color: colorScheme.onSurfaceVariant.withValues(
                                alpha: 0.7,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            if (shareFrom != null) _buildShareButton(context, shareFrom),
          ],
        ),
      ],
    );
  }

  /// Lấy thư mục làm việc của conversation cho nút Run trên khối lệnh shell.
  String? _resolveRunWorkingDirectory() {
    for (final candidate in [
      widget.session?.projectPath,
      widget.activeStream?.projectPath,
      widget.selectedProject?.path,
    ]) {
      final trimmed = candidate?.trim();
      if (trimmed != null && trimmed.isNotEmpty) return trimmed;
    }
    return null;
  }

  /// Nút chia sẻ lịch sử từ bước [stepIndex] tới tin mới nhất; ẩn khi chưa có session
  Widget _buildShareButton(BuildContext context, int stepIndex) {
    final onShare = widget.onShareFromStep;
    if (onShare == null || widget.session == null) {
      return const SizedBox.shrink();
    }
    return IconButton(
      key: Key('chat-share-$stepIndex'),
      tooltip: 'Chia sẻ lịch sử từ đây',
      visualDensity: VisualDensity.compact,
      iconSize: 16,
      constraints: const BoxConstraints(minWidth: 32, minHeight: 28),
      padding: EdgeInsets.zero,
      color: Theme.of(context).colorScheme.onSurfaceVariant,
      icon: const Icon(Icons.ios_share_rounded),
      onPressed: () => onShare(stepIndex),
    );
  }

  /// Tách chế độ PM context (`Full`, `Delta`, `Leaf`) từ thẻ `<muop-pm-context ...>`.
  String _extractPmContextMode(String rawContext) {
    final tagMatch = RegExp(
      r'<muop-pm-context\b[^>]*\bmode="([^"]+)"',
    ).firstMatch(rawContext);
    final tagMode = tagMatch?.group(1);
    if (tagMode != null) {
      switch (tagMode) {
        case 'full':
          return 'Full';
        case 'delta':
          return 'Delta';
        case 'leaf':
          return 'Leaf';
        default:
          return '';
      }
    }
    if (rawContext.contains('mode="full"')) return 'Full';
    if (rawContext.contains('mode="delta"')) return 'Delta';
    if (rawContext.contains('mode="leaf"')) return 'Leaf';
    return '';
  }

  /// Chip mở hộp thoại xem phần delta prompt (ngữ cảnh PM bị ẩn) trên bong bóng người dùng.
  Widget _buildDeltaPromptChip(
    BuildContext context, {
    required String hiddenContext,
    required int turnIndex,
    required bool isMobile,
  }) {
    final chatTheme = context.chatTheme;
    final highContrast = MediaQuery.highContrastOf(context);
    final mode = _extractPmContextMode(hiddenContext);
    final label = mode == 'Full' ? 'Delta prompt · Full' : 'Delta prompt';
    final pillRadius = BorderRadius.circular(999);

    return Tooltip(
      message: 'Xem phần delta prompt đã ẩn',
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: pillRadius,
          onTap: () => _showDeltaPromptDialog(context, hiddenContext),
          child: Container(
            key: ValueKey('user-delta-prompt-chip-$turnIndex'),
            padding: EdgeInsets.symmetric(
              horizontal: isMobile ? 7 : 10,
              vertical: isMobile ? 3 : 5,
            ),
            decoration: BoxDecoration(
              color: chatTheme.userBubbleText.withValues(
                alpha: highContrast ? 0.2 : 0.10,
              ),
              borderRadius: pillRadius,
              border: Border.all(
                color: chatTheme.userBubbleText.withValues(
                  alpha: highContrast ? 0.55 : 0.26,
                ),
                width: 0.85,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.layers_outlined,
                  size: isMobile ? 12 : 13,
                  color: chatTheme.userBubbleText.withValues(alpha: 0.9),
                ),
                const SizedBox(width: 4),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: isMobile ? 11 : 12,
                    height: isMobile ? 1.15 : 1.2,
                    fontWeight: FontWeight.w600,
                    color: chatTheme.userBubbleText,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Hộp thoại chỉ đọc hiển thị toàn bộ khối ngữ cảnh PM đã ẩn kèm nút sao chép.
  void _showDeltaPromptDialog(BuildContext context, String rawContext) {
    final mode = _extractPmContextMode(rawContext);
    var copied = false;
    Timer? resetTimer;

    unawaited(
      showDialog<void>(
        context: context,
        builder: (dialogContext) {
          final scheme = dialogContext.scheme;
          final textTheme = Theme.of(dialogContext).textTheme;
          final highContrast = MediaQuery.highContrastOf(dialogContext);

          return StatefulBuilder(
            builder: (dialogContext, setDialogState) {
              return Dialog(
                key: const Key('delta-prompt-dialog'),
                insetPadding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 20,
                ),
                backgroundColor: scheme.surfaceContainerHigh,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                  side: BorderSide(
                    color: highContrast
                        ? scheme.outline
                        : scheme.outlineVariant,
                    width: highContrast ? 1.2 : 0.8,
                  ),
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxWidth: 760,
                    maxHeight: 580,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 10, 6, 8),
                        child: Wrap(
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 6,
                          runSpacing: 4,
                          children: [
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.layers_outlined,
                                  size: 18,
                                  color: scheme.primary,
                                ),
                                const SizedBox(width: 8),
                                Flexible(
                                  child: Text(
                                    'Delta prompt',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: textTheme.titleSmall?.copyWith(
                                      fontWeight: FontWeight.w700,
                                      color: scheme.onSurface,
                                    ),
                                  ),
                                ),
                                if (mode.isNotEmpty) ...[
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: scheme.primaryContainer,
                                      borderRadius: BorderRadius.circular(999),
                                      border: highContrast
                                          ? Border.all(
                                              color: scheme.outline,
                                              width: 0.8,
                                            )
                                          : null,
                                    ),
                                    child: Text(
                                      mode,
                                      style: textTheme.labelSmall?.copyWith(
                                        fontWeight: FontWeight.w600,
                                        color: scheme.onPrimaryContainer,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                TextButton.icon(
                                  key: const Key('delta-prompt-copy-btn'),
                                  style: TextButton.styleFrom(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 4,
                                    ),
                                    minimumSize: Size.zero,
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                    visualDensity: VisualDensity.compact,
                                  ),
                                  icon: Icon(
                                    copied
                                        ? Icons.check_rounded
                                        : Icons.copy_rounded,
                                    size: 16,
                                  ),
                                  label: Text(
                                    copied ? 'Đã sao chép' : 'Sao chép',
                                  ),
                                  onPressed: () {
                                    unawaited(
                                      Clipboard.setData(
                                        ClipboardData(text: rawContext),
                                      ),
                                    );
                                    resetTimer?.cancel();
                                    setDialogState(() => copied = true);
                                    resetTimer = Timer(
                                      const Duration(milliseconds: 1800),
                                      () {
                                        if (!dialogContext.mounted) return;
                                        setDialogState(() => copied = false);
                                      },
                                    );
                                  },
                                ),
                                IconButton(
                                  key: const Key('delta-prompt-close-btn'),
                                  tooltip: 'Đóng',
                                  visualDensity: VisualDensity.compact,
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(
                                    minWidth: 32,
                                    minHeight: 32,
                                  ),
                                  icon: const Icon(Icons.close_rounded),
                                  onPressed: () =>
                                      Navigator.of(dialogContext).pop(),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      Divider(
                        height: 1,
                        color: highContrast
                            ? scheme.outline
                            : scheme.outlineVariant,
                      ),
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Container(
                            decoration: BoxDecoration(
                              color: scheme.surfaceContainerLowest,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: highContrast
                                    ? scheme.outline
                                    : scheme.outlineVariant,
                                width: 0.85,
                              ),
                            ),
                            child: SingleChildScrollView(
                              padding: const EdgeInsets.all(14),
                              child: SelectableText(
                                rawContext,
                                key: const Key('delta-prompt-content'),
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 12.5,
                                  height: 1.45,
                                  color: scheme.onSurface,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          );
        },
      ).whenComplete(() {
        resetTimer?.cancel();
      }),
    );
  }
}
