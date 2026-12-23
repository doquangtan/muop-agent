part of '../chat_canvas_view.dart';

extension _CanvasExtScroll on _ChatCanvasViewState {
  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;

    // Với ListView(reverse: true), pixels = 0.0 là đáy (đoạn chat mới nhất).
    final shouldShowBtn = pos.pixels > 240;
    if (shouldShowBtn != _showScrollToBottomNotifier.value) {
      _showScrollToBottomNotifier.value = shouldShowBtn;
    }
    if (pos.pixels < 120 && _hasUnreadNewMessagesNotifier.value) {
      _hasUnreadNewMessagesNotifier.value = false;
    }

    _maybeLoadOlderTurns();
  }

  /// Nạp thêm lịch sử khi banner đầu danh sách còn nằm trong khung nhìn.
  /// Được gọi lại sau mỗi lần nạp để tiếp tục cho đến khi banner bị đẩy ra ngoài
  /// hoặc hết dữ liệu cũ.
  void _maybeLoadOlderTurns() {
    if (!_scrollController.hasClients ||
        _isLoadingMoreTurns ||
        _hasOlderHistoryError ||
        _isSyncLocked) {
      return;
    }
    final session = widget.session;
    // Chờ nạp xong trang bước ban đầu của phiên trước khi phân trang lịch sử cũ
    if (session == null ||
        widget.isNewConversationMode ||
        session.steps.isEmpty) {
      return;
    }
    final pos = _scrollController.position;
    if (pos.maxScrollExtent - pos.pixels < pos.viewportDimension) {
      _loadOlderTurnsPage();
    }
  }

  void _scheduleOlderTurnsCheck() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _maybeLoadOlderTurns();
    });
  }

  Future<void> _loadOlderTurnsPage() async {
    final session = widget.session;
    if (session == null ||
        widget.isNewConversationMode ||
        session.steps.isEmpty ||
        _isLoadingMoreTurns ||
        _isSyncLocked) {
      return;
    }

    final actionToken = _conversationActionToken;
    final totalTurns = _countTurnGroups(session.steps);

    // 1. Nếu còn turn cũ trong bộ nhớ cục bộ, nạp thêm ngay lập tức không delay
    if (_loadedTurnCount < totalTurns) {
      _applyState(() {
        _loadedTurnCount = math.min(
          totalTurns,
          _loadedTurnCount + _ChatCanvasViewState._pageSize,
        );
      });
      _scheduleOlderTurnsCheck();
      return;
    }

    // 2. Nếu đã hiển thị hết turn cục bộ, gọi server nạp thêm một trang steps cũ hơn
    if (widget.onLoadOlderHistory != null && !_hasLoadedAllServerHistory) {
      _applyState(() {
        _isLoadingMoreTurns = true;
        _hasOlderHistoryError = false;
        _pendingServerTurnsExpand = true;
      });
      try {
        final hasMore = await widget.onLoadOlderHistory!();
        if (!mounted || actionToken != _conversationActionToken) return;
        final updatedTotalTurns = _countTurnGroups(
          widget.session?.steps ?? const [],
        );

        _applyState(() {
          if (updatedTotalTurns > totalTurns) {
            _pendingServerTurnsExpand = false;
            _loadedTurnCount = math.max(
              _loadedTurnCount,
              math.min(
                updatedTotalTurns,
                _loadedTurnCount + _ChatCanvasViewState._pageSize,
              ),
            );
          }
          if (hasMore == null) {
            // Lỗi mạng/timeout tạm thời: chỉ kết thúc lần tải lịch sử cũ, mở lại chat nếu phần mới nhất vẫn đồng bộ
            _pendingServerTurnsExpand = false;
            _hasOlderHistoryError = true;
          } else {
            _hasOlderHistoryError = false;
            if (!hasMore) {
              _hasLoadedAllServerHistory = true;
            }
          }
          _isLoadingMoreTurns = false;
        });
        if (hasMore != null) {
          _scheduleOlderTurnsCheck();
        }
      } catch (_) {
        if (mounted && actionToken == _conversationActionToken) {
          _applyState(() {
            _pendingServerTurnsExpand = false;
            _hasOlderHistoryError = true;
            _isLoadingMoreTurns = false;
          });
        }
      }
    }
  }

  /// Ẩn khung chat khi người dùng cuộn lên đọc tin cũ trên mobile (`delta > 0` với `reverse: true`),
  /// hiện lại ngay khi cuộn xuống nhẹ (`delta < 0`) hoặc ở gần đáy.
  void _handleMobileScrollDockVisibility(
    BuildContext context,
    ScrollUpdateNotification notification,
  ) {
    final pixels = notification.metrics.pixels;
    final delta = notification.scrollDelta ?? (pixels - _lastScrollPixels);
    _lastScrollPixels = pixels;

    final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
    if (keyboardOpen || _shouldForceShowComposerOnLock || pixels <= 64) {
      _scrollAccumDelta = 0.0;
      if (_composerHiddenOnScrollNotifier.value) {
        _composerHiddenOnScrollNotifier.value = false;
      }
      return;
    }

    if (!_userDragging && notification.dragDetails == null) return;
    if (delta == 0) return;

    // Đổi hướng cuộn -> reset bộ đếm để phản hồi nhanh khi cuộn ngược lại
    if ((delta > 0 && _scrollAccumDelta < 0) ||
        (delta < 0 && _scrollAccumDelta > 0)) {
      _scrollAccumDelta = 0.0;
    }
    _scrollAccumDelta += delta;

    // Cuộn lên đọc lịch sử cũ (delta > 0) >= 24px -> ẩn chat box
    if (_scrollAccumDelta >= 24 && pixels > 80) {
      if (!_composerHiddenOnScrollNotifier.value) {
        _composerHiddenOnScrollNotifier.value = true;
      }
    }
    // Cuộn xuống nhẹ (delta < 0) >= 14px -> hiện lại chat box
    else if (_scrollAccumDelta <= -14) {
      if (_composerHiddenOnScrollNotifier.value) {
        _composerHiddenOnScrollNotifier.value = false;
      }
    }
  }

  void _scrollToBottom({bool animated = true}) {
    if (_hasUnreadNewMessagesNotifier.value) {
      _hasUnreadNewMessagesNotifier.value = false;
    }
    if (_composerHiddenOnScrollNotifier.value) {
      _composerHiddenOnScrollNotifier.value = false;
    }
    _scrollAccumDelta = 0.0;
    if (!_scrollController.hasClients) return;
    final shouldAnimate = animated && !reduceMotionOf(context);
    if (shouldAnimate) {
      _scrollController.animateTo(
        0.0,
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOutCubic,
      );
    } else {
      _scrollController.jumpTo(0.0);
    }
  }

  Widget _buildLoadMoreOlderTurnsBanner(
    BuildContext context, {
    required int remainingCount,
    required int loadedCount,
    required int totalCount,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final nextBatch = math.min(_ChatCanvasViewState._pageSize, remainingCount);

    final highContrast = MediaQuery.highContrastOf(context);
    final bannerDisabled = _isLoadingMoreTurns || _isSyncLocked;

    return Padding(
      padding: const EdgeInsets.only(bottom: 18, top: 6),
      child: Center(
        child: InkWell(
          key: const Key('chat-load-more-older-banner'),
          borderRadius: BorderRadius.circular(20),
          onTap: bannerDisabled
              ? null
              : () {
                  _hasOlderHistoryError = false;
                  _loadOlderTurnsPage();
                },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
            decoration: BoxDecoration(
              color: highContrast
                  ? colorScheme.surfaceContainerHigh
                  : colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: _hasOlderHistoryError
                    ? (highContrast
                          ? colorScheme.error
                          : colorScheme.error.withAlpha(140))
                    : (highContrast
                          ? colorScheme.outline
                          : colorScheme.outlineVariant),
                width: highContrast ? 1.2 : 1.0,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_isLoadingMoreTurns) ...[
                  SizedBox(
                    width: 14,
                    height: 14,
                    child: ThrottledSpinner(
                      strokeWidth: 2,
                      color: colorScheme.primary,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      'Đang tải thêm đoạn chat cũ...',
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: colorScheme.primary,
                      ),
                    ),
                  ),
                ] else if (_hasOlderHistoryError) ...[
                  Icon(
                    Icons.refresh_rounded,
                    size: 15,
                    color: colorScheme.error,
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      'Không tải được lịch sử cũ • Nhấn để thử lại',
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: colorScheme.error,
                      ),
                    ),
                  ),
                ] else ...[
                  Icon(
                    Icons.history_rounded,
                    size: 15,
                    color: colorScheme.primary,
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      remainingCount > 0
                          ? 'Tải thêm $nextBatch đoạn hội thoại cũ ($loadedCount/$totalCount)'
                          : 'Nhấn hoặc cuộn để tải thêm lịch sử từ Server...',
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: colorScheme.onSurface,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
