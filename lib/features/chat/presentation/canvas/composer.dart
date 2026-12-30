part of '../chat_canvas_view.dart';

/// Thay hành động dán của TextField: gọi [_onPaste] (xử lý ảnh, tệp hoặc text).
class _ComposerPasteAction extends Action<PasteTextIntent> {
  _ComposerPasteAction(this._onPaste);

  final void Function() _onPaste;

  @override
  Object? invoke(PasteTextIntent intent) {
    _onPaste();
    return null;
  }
}

/// Phân loại lý do khóa khung chat và thao tác hội thoại.
enum _ChatLockKind {
  /// Đang tải hội thoại, đồng bộ tin mới, xác nhận tin đầu hoặc tải thêm lịch sử cũ.
  syncLoading,

  /// Mất kết nối hoặc lỗi đồng bộ / tải chi tiết (tắt spinner, cho phép "Thử lại").
  syncError,

  /// Kế hoạch PM của chuỗi conversation đang chạy (chỉ là banner trạng thái, không khóa khung chat).
  pmLocked,

  /// Lịch tự gửi lại (retry) hoặc tin hẹn giờ đang đếm ngược.
  countdown,
}

/// Trạng thái PM Mode gần nhất (gồm `lock`) theo từng instance `_ChatCanvasViewState`,
/// giữ ngoài `chat_canvas_view.dart` để không mở rộng phạm vi sửa file.
final Expando<PmModeStatus> _pmModeStatusByState = Expando<PmModeStatus>(
  'pmModeStatus',
);

/// Tập `planId` đã được `GET /api/delegation/pm-mode` xác nhận mở khóa trong lúc `_pmPlans` chờ đối soát.
final Expando<Set<String>> _serverUnlockedPlanIdsByState = Expando<Set<String>>(
  'pmServerUnlockedPlanIds',
);

/// Các `clientMessageId` đã bị từ chối với lỗi `pmLocked` đã xử lý khôi phục nháp và đối soát.
final Expando<Set<String>> _handledPmLockOutgoingIdsByState =
    Expando<Set<String>>('pmHandledPmLockOutgoingIds');
final Expando<String> _pmLockOutgoingSidByState = Expando<String>(
  'pmLockOutgoingSid',
);

class _ChatLock {
  const _ChatLock({
    required this.kind,
    required this.reason,
    this.canRetry = false,
    this.pmPlanId,
  });

  final _ChatLockKind kind;
  final String reason;
  final bool canRetry;

  /// Kế hoạch PM đang khóa chat (chỉ có khi [kind] là `pmLocked`): để hiện nút Hủy kế hoạch.
  final String? pmPlanId;
}

/// Nút Hủy kế hoạch trên banner khóa PM. Giữ trạng thái bận riêng: bấm là hiện "Đang hủy…"
/// và khóa nút ngay, dữ liệu chỉ đổi khi máy chủ xác nhận (mục 00 AGENTS.md).
class _PmCancelPlanButton extends StatefulWidget {
  const _PmCancelPlanButton({required this.color, required this.onCancel});

  final Color color;
  final Future<void> Function() onCancel;

  @override
  State<_PmCancelPlanButton> createState() => _PmCancelPlanButtonState();
}

class _PmCancelPlanButtonState extends State<_PmCancelPlanButton> {
  bool _busy = false;

  Future<void> _press() async {
    if (_busy) return;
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
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await widget.onCancel();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return TextButton.icon(
      key: const Key('composer-pm-cancel-plan-button'),
      style: TextButton.styleFrom(
        visualDensity: VisualDensity.compact,
        foregroundColor: widget.color,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        minimumSize: const Size(0, 28),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      onPressed: _busy ? null : _press,
      icon: _busy
          ? SizedBox(
              width: 14,
              height: 14,
              child: ThrottledSpinner(
                size: 13,
                strokeWidth: 2,
                color: widget.color,
              ),
            )
          : const Icon(Icons.stop_circle_outlined, size: 15),
      label: Text(
        _busy ? 'Đang hủy…' : 'Hủy kế hoạch',
        style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
      ),
    );
  }
}

extension _CanvasExtComposer on _ChatCanvasViewState {
  static bool _isLoadingSyncReason(String reason) {
    final lower = reason.trim().toLowerCase();
    return lower.startsWith('đang ');
  }

  /// Khóa đồng bộ/tải dữ liệu: chặn MỌI thao tác làm thay đổi hội thoại (kể cả dừng, lịch,
  /// retry, quyền, câu hỏi, duyệt plan và menu đã mở), nhưng vẫn cho đọc, cuộn, đổi chat,
  /// thoát và bấm "Thử lại" đồng bộ.
  _ChatLock? _syncInteractionLock() {
    final sync = widget.syncBlockedReason?.trim();
    if (sync != null && sync.isNotEmpty) {
      final loading = _isLoadingSyncReason(sync);
      return _ChatLock(
        kind: loading ? _ChatLockKind.syncLoading : _ChatLockKind.syncError,
        reason: sync,
        canRetry: !loading && widget.onRetrySync != null,
      );
    }
    if (!widget.isNewConversationMode && widget.isDetailLoading) {
      return const _ChatLock(
        kind: _ChatLockKind.syncLoading,
        reason: 'Đang tải hội thoại…',
      );
    }
    if (!widget.isNewConversationMode && widget.detailFailed) {
      return _ChatLock(
        kind: _ChatLockKind.syncError,
        reason: 'Không tải được hội thoại.',
        canRetry: widget.onRetrySync != null,
      );
    }
    if (_isLoadingMoreTurns) {
      return const _ChatLock(
        kind: _ChatLockKind.syncLoading,
        reason: 'Đang tải lịch sử cũ…',
      );
    }
    return null;
  }

  bool get _isSyncLocked => _syncInteractionLock() != null;

  /// Lý do khóa khung chat: đồng bộ/tải, lịch gửi lại (retry) đang đếm ngược,
  /// hoặc conversation đang có tin hẹn giờ chờ gửi. Null nếu được nhắn bình thường.
  /// Hủy (hoặc gửi ngay, hoặc tin đã gửi) thì khung mở lại.
  _ChatLock? _composerLock() {
    final syncLock = _syncInteractionLock();
    if (syncLock != null) return syncLock;
    final sid = widget.session?.id;
    if (sid == null || sid.isEmpty) return null;
    final retry = widget.pendingRetry;
    if (retry != null && retry.conversationId == sid) {
      final reason = retry.sending
          ? 'Đang gửi lại tin nhắn, vui lòng chờ.'
          : 'Đang chờ tự gửi lại lúc ${formatScheduleTime(retry.retryAt)}. '
                'Hủy hoặc gửi ngay để nhắn tiếp.';
      return _ChatLock(kind: _ChatLockKind.countdown, reason: reason);
    }
    final pending = widget.pendingSchedules
        .where((s) => s.conversationId == sid)
        .toList();
    if (pending.isEmpty) return null;
    final first = pending.reduce((a, b) => a.runAt.isBefore(b.runAt) ? a : b);
    return _ChatLock(
      kind: _ChatLockKind.countdown,
      reason:
          'Đang hẹn giờ gửi lúc ${formatScheduleTime(first.runAt)}. '
          'Hủy hẹn giờ để nhắn tiếp.',
    );
  }

  /// Banner trạng thái kế hoạch PM đang chạy (kèm nút Hủy kế hoạch). KHÔNG khóa khung chat: chỉ hiển thị
  /// và khóa nút bật/tắt PM cùng chọn model/mức suy nghĩ ([_isPmControlsLocked]).
  _ChatLock? _pmPlanBanner() {
    final sid = widget.session?.id;
    if (sid == null || sid.isEmpty) return null;
    final pmLock = _pmLockForSession(sid);
    if (pmLock == null) return null;
    return _ChatLock(
      kind: _ChatLockKind.pmLocked,
      reason: pmLockReason(pmLock.completed, pmLock.total),
      pmPlanId: pmLock.planId,
    );
  }

  /// Kế hoạch PM của conversation đang chạy: khóa nút bật/tắt PM Mode, chọn model và mức suy nghĩ
  /// (đổi các thứ này giữa chừng làm hỏng vòng lặp điều phối). Gửi tin vẫn bình thường.
  bool get _isPmControlsLocked => _pmPlanBanner() != null;

  String? _composerBlockReason() => _composerLock()?.reason;

  bool get _isComposerLocked => _composerLock() != null;

  /// Chỉ ép hiện lại chat box đang ẩn theo cuộn với các khóa cần người dùng nhìn/xử lý
  /// (mất kết nối, lỗi đồng bộ, đếm ngược retry/hẹn giờ, hoặc tải trang đầu).
  /// Khi đang nạp thêm trang lịch sử cũ (dù từ `_isLoadingMoreTurns` hay `ConversationSyncController`),
  /// giữ nguyên trạng thái ẩn để chat box không bật lên giữa lúc đọc lịch sử.
  bool get _shouldForceShowComposerOnLock {
    final lock = _composerLock();
    if (lock == null) return false;
    if (lock.kind == _ChatLockKind.syncLoading) {
      final lower = lock.reason.toLowerCase();
      if (_isLoadingMoreTurns ||
          lower.contains('lịch sử cũ') ||
          lower.contains('lịch sử hội thoại')) {
        return false;
      }
    }
    return true;
  }

  PmModeLock? _pmLockForSession(String sid) {
    final status = _pmModeStatusByState[this];
    if (status != null && status.conversationId == sid && status.lock != null) {
      return status.lock;
    }
    final unlockedIds = _serverUnlockedPlanIdsByState[this] ?? const <String>{};
    for (final plan in _pmPlans) {
      final matches =
          plan.parentConversationId == sid || plan.rootConversationId == sid;
      if (matches && plan.isChatLocking && !unlockedIds.contains(plan.planId)) {
        return PmModeLock(
          planId: plan.planId,
          status: plan.status,
          total: plan.lockTotalCount,
          completed: plan.lockCompletedCount,
          running: plan.runningCount,
        );
      }
    }
    return null;
  }

  void _handlePmModeStatusChanged(String sid, PmModeStatus? status) {
    if (!mounted || widget.session?.id != sid) return;
    if (status != null &&
        status.conversationId.isNotEmpty &&
        status.conversationId != sid) {
      return;
    }
    final rawPrev = _pmModeStatusByState[this];
    final prev = (rawPrev != null && rawPrev.conversationId == sid)
        ? rawPrev
        : null;
    _pmModeStatusByState[this] = status;
    final unlockedIds = _serverUnlockedPlanIdsByState[this] ??= <String>{};
    var unlockChanged = false;
    if (status?.lock != null) {
      unlockChanged = unlockedIds.remove(status!.lock!.planId);
    } else if (prev?.lock != null && status != null && status.lock == null) {
      unlockChanged = unlockedIds.add(prev!.lock!.planId);
      unawaited(_refreshPmPlans());
    }
    if (prev?.lock != status?.lock || unlockChanged) {
      _applyState(() {});
    }
  }

  void _pruneServerUnlockedPlanIds(List<PmPlan> freshPlans) {
    final unlockedIds = _serverUnlockedPlanIdsByState[this];
    if (unlockedIds == null || unlockedIds.isEmpty) return;
    final stillLocking = {
      for (final p in freshPlans)
        if (p.isChatLocking) p.planId,
    };
    unlockedIds.removeWhere((id) => !stillLocking.contains(id));
  }

  void _scheduleCheckPmLockSendError() {
    final sid = widget.session?.id ?? '';
    if (sid.isEmpty) return;
    if (_pmLockOutgoingSidByState[this] != sid) {
      _pmLockOutgoingSidByState[this] = sid;
      _handledPmLockOutgoingIdsByState[this] = <String>{};
    }
    final handled = _handledPmLockOutgoingIdsByState[this] ??= <String>{};
    OutgoingMessage? match;
    for (final msg in widget.outgoingMessages) {
      if (msg.status != OutgoingStatus.failed ||
          handled.contains(msg.id) ||
          !isPmLockError(msg.error)) {
        continue;
      }
      final msgRoom = msg.effectiveRoomId;
      if (msgRoom == sid || msg.targetKey == sid || msgRoom.isEmpty) {
        match = msg;
        break;
      }
    }
    if (match == null) return;
    final failedMsg = match;
    handled.add(failedMsg.id);
    final actionToken = _conversationActionToken;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          actionToken != _conversationActionToken ||
          widget.session?.id != sid) {
        return;
      }
      _applyPmLockSendFailure(sid, actionToken, failedMsg);
    });
  }

  void _applyPmLockSendFailure(
    String sid,
    int actionToken,
    OutgoingMessage msg,
  ) {
    var restoredImages = false;
    if (_promptController.text.trim().isEmpty && msg.text.isNotEmpty) {
      _promptController.value = TextEditingValue(
        text: msg.text,
        selection: TextSelection.collapsed(offset: msg.text.length),
      );
    }
    if (_pendingImages.isEmpty && msg.images.isNotEmpty) {
      _pendingImages = msg.images;
      restoredImages = true;
    }
    if (restoredImages) {
      _applyState(() {});
    }
    final message = msg.error.trim().isNotEmpty
        ? msg.error.trim()
        : 'Kế hoạch PM đang chạy. Khung chat tạm khóa.';
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(message), backgroundColor: context.scheme.error),
    );
    unawaited(_reconcilePmLockAfterSendError(sid, actionToken));
  }

  Future<void> _reconcilePmLockAfterSendError(
    String sid,
    int actionToken,
  ) async {
    final status = await widget.pmPlansRepository.fetchPmMode(
      widget.serverBaseUrl,
      sid,
    );
    if (!mounted ||
        actionToken != _conversationActionToken ||
        widget.session?.id != sid) {
      return;
    }
    if (status != null) {
      _handlePmModeStatusChanged(sid, status);
    }
    await _refreshPmPlans();
  }

  /// Hủy kế hoạch PM đang khóa chat: máy chủ ngắt mọi worker con rồi đóng kế hoạch.
  /// Sau đó đối soát `GET` (pm-mode + danh sách kế hoạch) để khóa mở đúng theo trạng thái thật.
  Future<void> _cancelPmPlan(String planId) async {
    final sid = widget.session?.id;
    final actionToken = _conversationActionToken;
    final res = await widget.pmPlansRepository.cancelPlan(
      widget.serverBaseUrl,
      planId: planId,
    );
    if (!mounted) return;
    final error = res.error;
    if (error != null && error.isNotEmpty) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(error), backgroundColor: context.scheme.error),
      );
    }
    if (sid == null || actionToken != _conversationActionToken) return;
    final status = await widget.pmPlansRepository.fetchPmMode(
      widget.serverBaseUrl,
      sid,
    );
    if (!mounted ||
        actionToken != _conversationActionToken ||
        widget.session?.id != sid) {
      return;
    }
    if (status != null) {
      _handlePmModeStatusChanged(sid, status);
    }
    await _refreshPmPlans();
  }

  /// Khóa một khu vực tương tác trong luồng chat (thẻ quyền, kế hoạch, câu hỏi, lịch...)
  /// mà vẫn cho phép cử chỉ cuộn đi qua nhờ [IgnorePointer]. Chặn cả focus/phím tắt.
  ///
  /// Luôn giữ nguyên cấu trúc widget (không rẽ nhánh `if (!locked) return child`) để các
  /// widget có trạng thái bên trong (`PermissionModeChip`, `PmModeChip`, `PmPlanBannerCard`,
  /// thẻ quyền/câu hỏi...) không bị unmount/remount và tải lại API mỗi lần khóa/mở khóa
  /// (ví dụ khi tải trang lịch sử cũ hoặc đổi trạng thái chạy).
  Widget _lockInteractiveArea({required bool locked, required Widget child}) {
    return IgnorePointer(
      ignoring: locked,
      child: Focus(
        canRequestFocus: false,
        skipTraversal: locked,
        descendantsAreFocusable: !locked,
        descendantsAreTraversable: !locked,
        child: Opacity(
          opacity: locked ? 0.55 : 1.0,
          child: Semantics(container: true, child: child),
        ),
      ),
    );
  }

  void _handleSend() {
    if (_voiceController.isBusy) {
      unawaited(_voiceController.cancelRecording(restoreText: false));
    }
    final text = _promptController.text.trim();
    final images = _pendingImages;
    final blocked = _composerBlockReason();
    if (blocked != null) {
      // Khung chat bị khóa: giữ nguyên nội dung và ảnh đang soạn, chỉ báo lý do
      _showComposerNotice(blocked);
      return;
    }
    if ((text.isEmpty && images.isEmpty) || widget.isSending) return;
    final actionToken = _conversationActionToken;
    _promptController.clear();
    _applyState(() {
      _pendingImages = const [];
    });
    widget.onSendMessage(text, images);
    Future.delayed(const Duration(milliseconds: 100), () {
      if (mounted && actionToken == _conversationActionToken) {
        _scrollToBottom(animated: true);
      }
    });
  }

  /// Lý do không thể hẹn giờ với nội dung hiện tại; null nếu được phép
  String? _scheduleBlockReason(String text) {
    final blocked = _composerBlockReason();
    if (blocked != null) return blocked;
    if (widget.onScheduleSend == null) {
      return 'Mở một conversation trước khi hẹn giờ gửi';
    }
    if (text.isEmpty) return 'Nhập nội dung trước khi hẹn giờ gửi';
    if (_pendingImages.isNotEmpty) {
      return 'Hẹn giờ chưa hỗ trợ tệp hoặc ảnh đính kèm: bỏ đính kèm hoặc gửi ngay';
    }
    return null;
  }

  /// Mở bảng chọn giờ. 0 giây thì gửi ngay như nút gửi thường; có giờ thì đặt lịch và xóa ô nhập.
  Future<void> _openScheduleSheet() async {
    final actionToken = _conversationActionToken;
    final text = _promptController.text.trim();
    final reason = _scheduleBlockReason(text);
    if (reason != null) {
      _showComposerNotice(reason);
      return;
    }
    final seconds = await showScheduleSendSheet(context: context);
    if (!mounted ||
        seconds == null ||
        actionToken != _conversationActionToken) {
      return;
    }
    // Kiểm tra lại ngay trước khi gửi lệnh sau khi đóng hộp chọn giờ
    if (seconds == 0) {
      if (_isComposerLocked) {
        _showComposerNotice(_composerBlockReason()!);
        return;
      }
      _handleSend();
      return;
    }
    final recheckReason = _scheduleBlockReason(text);
    if (recheckReason != null) {
      _showComposerNotice(recheckReason);
      return;
    }
    final schedule = widget.onScheduleSend;
    if (schedule == null) return;
    // Giữ nguyên nội dung cho tới khi máy chủ xác nhận; trong lúc chờ thanh ghim hiện "đang đặt lịch"
    final result = await schedule(text, seconds);
    if (!mounted || actionToken != _conversationActionToken) return;
    if (result.ok) {
      // Chỉ xóa nếu người dùng chưa gõ thêm gì trong lúc chờ
      if (_promptController.text.trim() == text) _promptController.clear();
    } else {
      _showComposerNotice(result.message);
    }
  }

  Future<void> _cancelSchedule(ScheduledSend schedule) async {
    if (_isSyncLocked) return;
    final cancel = widget.onCancelSchedule;
    if (cancel == null) return;
    final actionToken = _conversationActionToken;
    final ok = await cancel(schedule.id);
    // Hủy xong mới trả nội dung lại ô nhập (nếu đang trống và chưa đổi conversation). Lỗi do dashboard báo.
    if (!mounted || !ok || actionToken != _conversationActionToken) return;
    if (_promptController.text.trim().isEmpty) {
      _promptController.text = schedule.prompt;
    }
  }

  void _showComposerNotice(String message) {
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(message)));
  }

  bool get _isReadingAttachments =>
      _readingAttachmentsCount > 0 &&
      _readingAttachmentsToken == _conversationActionToken;

  /// Lý do không cho nhận thêm tệp/ảnh đính kèm (khung chat đang khóa hoặc đang gửi).
  String? _attachmentBlockedReason() {
    final blocked = _composerBlockReason();
    if (blocked != null) return blocked;
    if (widget.isSending) return 'Đang gửi tin nhắn, vui lòng chờ.';
    return null;
  }

  /// Xử lý tệp/ảnh được kéo thả vào khung chat.
  Future<void> _handleDroppedFiles(List<XFile> files) async {
    final blocked = _attachmentBlockedReason();
    if (blocked != null) {
      _showComposerNotice(blocked);
      return;
    }
    if (files.isEmpty) return;
    await _addAttachments(files);
  }

  /// Chọn ảnh từ máy (desktop: hộp thoại file; iOS: Thư viện Ảnh; Android: trình chọn file/ảnh của hệ thống)
  Future<void> _pickComposerImages() async {
    final blocked = _attachmentBlockedReason();
    if (blocked != null) {
      _showComposerNotice(blocked);
      return;
    }
    final actionToken = _conversationActionToken;
    final startDraftKey = _draftKey(widget);
    if (_pendingImages.length >= kMaxChatAttachments) {
      _showComposerNotice(
        'Tối đa $kMaxChatAttachments đính kèm cho mỗi tin nhắn',
      );
      return;
    }
    final currentImages = _pendingImages.where((a) => a.isImage).length;
    if (currentImages >= kMaxChatImages) {
      _showComposerNotice('Tối đa $kMaxChatImages ảnh cho mỗi tin nhắn');
      return;
    }
    final List<PlatformFile> files;
    try {
      final request = composerImagePickRequest(defaultTargetPlatform);
      files = await FilePicker.pickFiles(
        type: request.type,
        allowedExtensions: request.allowedExtensions,
        darwinOptions: request.darwinOptions,
      );
    } catch (e) {
      // Plugin lỗi (ví dụ thiếu entitlement trên macOS): báo rõ thay vì không có gì xảy ra
      if (mounted) _showComposerNotice('Không mở được hộp thoại chọn ảnh: $e');
      return;
    }
    if (!mounted ||
        files.isEmpty ||
        actionToken != _conversationActionToken ||
        _draftKey(widget) != startDraftKey ||
        _attachmentBlockedReason() != null) {
      return;
    }

    await _addAttachments(
      files,
      actionToken: actionToken,
      startDraftKey: startDraftKey,
      imageOnly: true,
    );
  }

  /// Hàm dùng chung nhận danh sách tệp/ảnh từ FilePicker ([PlatformFile]), kéo thả ([DropItem]/[XFile])
  /// hoặc dán tệp từ clipboard ([XFile]). Bảo toàn thứ tự, bỏ qua thư mục, kiểm tra giới hạn
  /// (10 đính kèm, 6 ảnh, 20 MB/tệp) và hiện trạng thái "Đang đọc tệp…" ngay trong khung hình đầu.
  Future<void> _addAttachments(
    Iterable<Object> files, {
    int? actionToken,
    String? startDraftKey,
    bool imageOnly = false,
  }) async {
    final blocked = _attachmentBlockedReason();
    if (blocked != null) {
      _showComposerNotice(blocked);
      return;
    }
    final items = files.toList(growable: false);
    if (items.isEmpty) return;

    final token = actionToken ?? _conversationActionToken;
    final draftKey = startDraftKey ?? _draftKey(widget);

    // Phản hồi ngay trong khung hình đầu (quy tắc UI 1) trước khi đọc byte bất đồng bộ.
    _applyState(() {
      if (_readingAttachmentsToken != token) {
        _readingAttachmentsToken = token;
        _readingAttachmentsCount = 1;
      } else {
        _readingAttachmentsCount++;
      }
    });

    final added = <ChatImageAttachment>[];
    final errors = <String>[];
    var skippedDirectories = 0;

    try {
      var totalCount = _pendingImages.length;
      var imageCount = _pendingImages.where((a) => a.isImage).length;

      for (final item in items) {
        if (!mounted ||
            token != _conversationActionToken ||
            _draftKey(widget) != draftKey) {
          return;
        }
        if (item is DropItemDirectory) {
          skippedDirectories++;
          continue;
        }

        final String name;
        final String? fallbackMime;
        Uint8List? appleBookmark;
        Future<int?> Function() readLength;
        Future<Uint8List> Function() readBytes;

        if (item is PlatformFile) {
          name = item.name.trim().isNotEmpty ? item.name.trim() : 'file';
          fallbackMime = null;
          readLength = item.length;
          readBytes = item.readAsBytes;
        } else if (item is XFile) {
          final rawName = item.name.trim();
          final fromPath = clipboardFileBaseName(item.path);
          name = rawName.isNotEmpty
              ? rawName
              : (fromPath.isNotEmpty ? fromPath : 'file');
          fallbackMime = item.mimeType;
          if (item is DropItem) {
            appleBookmark = item.extraAppleBookmark;
          }
          readLength = () async => await item.length();
          readBytes = item.readAsBytes;
        } else {
          continue;
        }

        final mime = guessAttachmentMimeType(
          name,
          fallbackMimeType: fallbackMime,
        );
        final isImg = isSupportedChatImageMime(mime);

        if (imageOnly && !isImg) {
          errors.add('$name: chỉ hỗ trợ PNG, JPEG, WebP');
          continue;
        }
        if (totalCount >= kMaxChatAttachments) {
          errors.add('Tối đa $kMaxChatAttachments đính kèm cho mỗi tin nhắn');
          break;
        }
        if (isImg && imageCount >= kMaxChatImages) {
          errors.add('$name: tối đa $kMaxChatImages ảnh cho mỗi tin nhắn');
          continue;
        }

        var accessedSecurityBookmark = false;
        try {
          if (appleBookmark != null && appleBookmark.isNotEmpty) {
            try {
              accessedSecurityBookmark = await DesktopDrop.instance
                  .startAccessingSecurityScopedResource(
                    bookmark: appleBookmark,
                  );
            } catch (_) {
              accessedSecurityBookmark = false;
            }
          }

          int? size;
          try {
            size = await readLength();
          } catch (e) {
            if (_isDirectoryReadError(e)) {
              skippedDirectories++;
              continue;
            }
            errors.add('$name: không đọc được tệp');
            continue;
          }
          if (!mounted ||
              token != _conversationActionToken ||
              _draftKey(widget) != draftKey) {
            return;
          }
          if (size != null && size > kMaxChatAttachmentBytes) {
            errors.add('$name: vượt quá 20 MB');
            continue;
          }

          final Uint8List bytes;
          try {
            bytes = await readBytes();
          } catch (e) {
            if (_isDirectoryReadError(e)) {
              skippedDirectories++;
              continue;
            }
            errors.add('$name: không đọc được tệp');
            continue;
          }
          if (!mounted ||
              token != _conversationActionToken ||
              _draftKey(widget) != draftKey) {
            return;
          }
          if (bytes.length > kMaxChatAttachmentBytes) {
            errors.add('$name: vượt quá 20 MB');
            continue;
          }

          added.add(
            ChatImageAttachment(name: name, mimeType: mime, bytes: bytes),
          );
          totalCount++;
          if (isImg) imageCount++;
        } finally {
          if (accessedSecurityBookmark &&
              appleBookmark != null &&
              appleBookmark.isNotEmpty) {
            try {
              await DesktopDrop.instance.stopAccessingSecurityScopedResource(
                bookmark: appleBookmark,
              );
            } catch (_) {
              // Bỏ qua nếu plugin không sẵn sàng khi đóng tài nguyên
            }
          }
        }
      }

      if (!mounted ||
          token != _conversationActionToken ||
          _draftKey(widget) != draftKey) {
        return;
      }
      final lockedAfter = _attachmentBlockedReason();
      if (lockedAfter != null) {
        _showComposerNotice(lockedAfter);
        return;
      }

      if (added.isNotEmpty) {
        var curTotal = _pendingImages.length;
        var curImages = _pendingImages.where((a) => a.isImage).length;
        final accepted = <ChatImageAttachment>[];
        for (final att in added) {
          if (curTotal >= kMaxChatAttachments) {
            errors.add('Tối đa $kMaxChatAttachments đính kèm cho mỗi tin nhắn');
            break;
          }
          if (att.isImage && curImages >= kMaxChatImages) {
            errors.add(
              '${att.name}: tối đa $kMaxChatImages ảnh cho mỗi tin nhắn',
            );
            continue;
          }
          accepted.add(att);
          curTotal++;
          if (att.isImage) curImages++;
        }
        if (accepted.isNotEmpty) {
          _applyState(() => _pendingImages = [..._pendingImages, ...accepted]);
        }
      }

      if (errors.isNotEmpty) {
        final unique = <String>[];
        for (final e in errors) {
          if (!unique.contains(e)) unique.add(e);
        }
        _showComposerNotice(unique.join(' · '));
      } else if (added.isEmpty && skippedDirectories > 0) {
        _showComposerNotice('Bỏ qua thư mục: chỉ hỗ trợ đính kèm tệp');
      }
    } finally {
      if (mounted && _readingAttachmentsToken == token) {
        _applyState(() {
          _readingAttachmentsCount = math.max(0, _readingAttachmentsCount - 1);
        });
      }
    }
  }

  static bool _isDirectoryReadError(Object error) {
    final msg = error.toString().toLowerCase();
    return msg.contains('is a directory') || msg.contains('eisdir');
  }

  Widget _buildReadingAttachmentsRow(
    ColorScheme colorScheme,
    TextTheme textTheme,
    bool isMobile,
  ) {
    return Padding(
      key: const Key('composer-reading-attachments'),
      padding: EdgeInsets.fromLTRB(
        isMobile ? 12 : 16,
        2,
        isMobile ? 12 : 16,
        6,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ThrottledSpinner(
            size: 13,
            strokeWidth: 2,
            color: colorScheme.primary,
          ),
          const SizedBox(width: 8),
          Text(
            'Đang đọc tệp…',
            style: textTheme.labelSmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  /// Dải tệp và ảnh đang chờ gửi: ảnh giữ thumbnail, tệp hiện chip gọn cuộn ngang (không tràn ở 360 px)
  Widget _buildPendingImagesStrip(ColorScheme colorScheme, bool isMobile) {
    final size = isMobile ? 56.0 : 64.0;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        isMobile ? 12 : 16,
        isMobile ? 8 : 10,
        isMobile ? 12 : 16,
        0,
      ),
      child: SizedBox(
        height: size + 6,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: _pendingImages.length,
          separatorBuilder: (context, index) => const SizedBox(width: 8),
          itemBuilder: (context, index) {
            final attachment = _pendingImages[index];
            void removeAt() {
              if (_isComposerLocked) return;
              _applyState(() {
                _pendingImages = [..._pendingImages]..removeAt(index);
              });
            }

            if (!attachment.isImage) {
              return Center(
                child: ChatFileChip(
                  key: ValueKey('pending-file-$index'),
                  name: attachment.name,
                  sizeLabel: attachment.sizeLabel,
                  onUserBubble: false,
                  maxWidth: isMobile ? 196 : 220,
                  onRemove: _isComposerLocked ? null : removeAt,
                ),
              );
            }

            return Stack(
              clipBehavior: Clip.none,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: Image.memory(
                    attachment.bytes,
                    width: size,
                    height: size,
                    fit: BoxFit.cover,
                    cacheWidth: 160,
                    gaplessPlayback: true,
                    errorBuilder: (context, error, stack) => Container(
                      width: size,
                      height: size,
                      color: colorScheme.surfaceContainerHighest,
                      child: Icon(
                        Icons.broken_image_outlined,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
                if (!_isComposerLocked)
                  Positioned(
                    top: -6,
                    right: -6,
                    child: Tooltip(
                      message: 'Bỏ ${attachment.name}',
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: removeAt,
                        child: Container(
                          padding: const EdgeInsets.all(3),
                          decoration: BoxDecoration(
                            color: colorScheme.surface,
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: colorScheme.outlineVariant,
                              width: 0.8,
                            ),
                          ),
                          child: Icon(
                            Icons.close_rounded,
                            size: 13,
                            color: colorScheme.onSurface,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  KeyEventResult _handleComposerKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final isPasteShortcut =
        (key == LogicalKeyboardKey.keyV &&
            (HardwareKeyboard.instance.isControlPressed ||
                HardwareKeyboard.instance.isMetaPressed)) ||
        (key == LogicalKeyboardKey.insert &&
            HardwareKeyboard.instance.isShiftPressed);
    if (_isComposerLocked &&
        (key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter ||
            isPasteShortcut)) {
      return KeyEventResult.handled;
    }
    if (key != LogicalKeyboardKey.enter &&
        key != LogicalKeyboardKey.numpadEnter) {
      return KeyEventResult.ignored;
    }
    if (HardwareKeyboard.instance.isShiftPressed) return KeyEventResult.ignored;
    if (_promptController.value.composing.isValid) {
      return KeyEventResult.ignored;
    }
    _handleSend();
    return KeyEventResult.handled;
  }

  /// Ctrl+V / Cmd+V (và menu dán trên mobile). Thứ tự: ảnh clipboard (ảnh copy / ảnh chụp
  /// màn hình) → tệp đã copy trong trình quản lý tệp → văn bản tại vị trí con trỏ.
  Future<void> _handleComposerPaste() async {
    if (_isComposerLocked) return;
    final actionToken = _conversationActionToken;
    final startDraftKey = _draftKey(widget);
    ChatImageAttachment? image;
    try {
      image = await clipboardImageReader();
    } catch (_) {
      image = null;
    }
    if (!mounted ||
        _isComposerLocked ||
        actionToken != _conversationActionToken ||
        _draftKey(widget) != startDraftKey) {
      return;
    }
    if (image != null) {
      _attachPastedImage(image);
      return;
    }

    List<XFile> pastedFiles;
    try {
      pastedFiles = await clipboardFilesReader();
    } catch (_) {
      pastedFiles = const [];
    }
    if (!mounted ||
        _isComposerLocked ||
        actionToken != _conversationActionToken ||
        _draftKey(widget) != startDraftKey) {
      return;
    }
    if (pastedFiles.isNotEmpty) {
      await _addAttachments(
        pastedFiles,
        actionToken: actionToken,
        startDraftKey: startDraftKey,
      );
      return;
    }

    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (!mounted ||
        text == null ||
        text.isEmpty ||
        _isComposerLocked ||
        actionToken != _conversationActionToken ||
        _draftKey(widget) != startDraftKey) {
      return;
    }
    _insertTextAtSelection(text);
  }

  void _attachPastedImage(ChatImageAttachment image) {
    final blocked = _attachmentBlockedReason();
    if (blocked != null) {
      _showComposerNotice(blocked);
      return;
    }
    if (_pendingImages.length >= kMaxChatAttachments) {
      _showComposerNotice(
        'Tối đa $kMaxChatAttachments đính kèm cho mỗi tin nhắn',
      );
      return;
    }
    final currentImages = _pendingImages.where((a) => a.isImage).length;
    if (image.isImage && currentImages >= kMaxChatImages) {
      _showComposerNotice('Tối đa $kMaxChatImages ảnh cho mỗi tin nhắn');
      return;
    }
    if (image.bytes.length > kMaxChatAttachmentBytes) {
      _showComposerNotice('${image.name}: vượt quá 20 MB');
      return;
    }
    _applyState(() => _pendingImages = [..._pendingImages, image]);
  }

  void _insertTextAtSelection(String text) {
    final value = _promptController.value;
    final sel = value.selection.isValid
        ? value.selection
        : TextSelection.collapsed(offset: value.text.length);
    final newText = value.text.replaceRange(sel.start, sel.end, text);
    _promptController.value = TextEditingValue(
      text: newText,
      selection: TextSelection.collapsed(offset: sel.start + text.length),
    );
  }

  Widget _compactFieldIconButton({
    required String tooltip,
    required VoidCallback? onPressed,
    required Widget icon,
    double size = 32,
  }) {
    return IconButton(
      tooltip: tooltip,
      onPressed: onPressed,
      style: IconButton.styleFrom(
        minimumSize: Size(size, size),
        maximumSize: Size(size, size),
        padding: EdgeInsets.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      icon: icon,
    );
  }

  Widget _buildSendButton(ColorScheme colorScheme, bool isTurnRunning) {
    // Đang chạy: giữ nút gửi (gửi chèn) kèm vòng quay trắng rõ nét bên trong nút
    return SizedBox(
      width: 32,
      height: 32,
      child: Stack(
        alignment: Alignment.center,
        children: [
          IconButton.filled(
            key: const Key('composer-send-button'),
            tooltip: isTurnRunning
                ? 'Gửi chèn vào lượt đang chạy (Enter)'
                : 'Gửi tin nhắn (Enter)',
            onPressed: _composerBlockReason() != null ? null : _handleSend,
            style: IconButton.styleFrom(
              backgroundColor: colorScheme.primary,
              foregroundColor: colorScheme.onPrimary,
              minimumSize: const Size(32, 32),
              maximumSize: const Size(32, 32),
              shape: const CircleBorder(),
              padding: EdgeInsets.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            icon: Icon(
              Icons.arrow_upward_rounded,
              size: isTurnRunning ? 15 : 17,
            ),
          ),
          if (isTurnRunning)
            IgnorePointer(
              child: ThrottledSpinner(
                key: const Key('composer-send-spinner'),
                size: 28,
                strokeWidth: 2,
                color: colorScheme.onPrimary,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildAttachButton(ColorScheme colorScheme, {double size = 32}) {
    return _compactFieldIconButton(
      tooltip: _pendingImages.isEmpty
          ? 'Đính kèm ảnh'
          : 'Đính kèm ảnh (${_pendingImages.length})',
      onPressed:
          widget.isSending ||
              _isReadingAttachments ||
              _composerBlockReason() != null
          ? null
          : _pickComposerImages,
      icon: Badge(
        isLabelVisible: _pendingImages.isNotEmpty,
        label: Text('${_pendingImages.length}'),
        child: Icon(
          Icons.attach_file_rounded,
          size: 18,
          color: _pendingImages.isNotEmpty
              ? colorScheme.primary
              : colorScheme.onSurfaceVariant,
        ),
      ),
      size: size,
    );
  }

  Widget _buildScheduleButton(ColorScheme colorScheme, {double size = 32}) {
    return _compactFieldIconButton(
      tooltip: 'Hẹn giờ gửi',
      onPressed: _composerBlockReason() != null ? null : _openScheduleSheet,
      icon: Icon(
        Icons.schedule_send_rounded,
        size: 18,
        color: colorScheme.onSurfaceVariant,
      ),
      size: size,
    );
  }

  Widget _buildMicButton({double size = 32}) {
    return ComposerMicButton(
      controller: _voiceController,
      enabled: _composerBlockReason() == null && !widget.isSending,
      size: size,
    );
  }

  List<Widget> _buildLeadingControls(
    BuildContext context,
    ColorScheme colorScheme, {
    required bool isMobile,
    required bool composerLocked,
    required bool isTurnRunning,
  }) {
    return [
      // Nút Slash commands & Skills
      _compactFieldIconButton(
        tooltip: 'Lệnh / & Kỹ năng',
        onPressed: _composerBlockReason() != null
            ? null
            : () => _showSlashCommandsPicker(context),
        icon: Icon(
          Icons.terminal_rounded,
          size: 18,
          color: colorScheme.onSurfaceVariant,
        ),
        size: isMobile ? 30 : 32,
      ),
      // Quyền dùng tool (hỏi / toàn quyền) của provider đang chọn, ngay trong khung chat
      if (permissionProviderOf(widget.selectedModel) case final provider?)
        // Đổi quyền dùng tool không làm giữa lượt (đổi cấu hình sẽ dựng lại tiến trình)
        _lockInteractiveArea(
          locked: composerLocked || isTurnRunning,
          child: PermissionModeChip(
            serverAddress: widget.serverBaseUrl,
            provider: provider,
            repository:
                widget.permissionModeRepository ??
                AppDependencies.permissionMode,
            connectEvents: widget.connectEvents,
          ),
        ),
      if ((widget.session == null || widget.session!.id.isEmpty) &&
          widget.isNewConversationMode &&
          widget.onNewChatPmModeChanged != null)
        // Chat mới: chưa có conversation nên chỉ giữ lựa chọn ở bản nháp, lượt đầu gửi `pmMode: true`
        _lockInteractiveArea(
          locked: composerLocked || widget.isSending,
          child: NewChatPmModeChip(
            serverAddress: widget.serverBaseUrl,
            enabled: widget.newChatPmMode,
            onChanged: widget.onNewChatPmModeChanged!,
            repository: widget.pmPlansRepository,
          ),
        ),
      if (widget.session != null && widget.session!.id.isNotEmpty)
        _lockInteractiveArea(
          locked: composerLocked || isTurnRunning || _isPmControlsLocked,
          child: PmModeChip(
            serverAddress: widget.serverBaseUrl,
            conversationId: widget.session!.id,
            repository: widget.pmPlansRepository,
            connectEvents: widget.connectEvents,
            onStatusChanged: (status) =>
                _handlePmModeStatusChanged(widget.session!.id, status),
          ),
        ),
    ];
  }

  /// [3] KHUNG NHẬP CHAT GỌN KIỂU TELEGRAM LIQUID GLASS — Toàn bộ icon nằm trong TextField.
  /// Trên màn mobile / hẹp: đưa toàn bộ nút điều khiển lên hàng trên bên trong khung text field;
  /// hàng dưới chỉ giữ ô nhập, nút đính kèm và nút gửi.
  Widget _buildAntigravityComposer(
    BuildContext context,
    bool isMobile,
    bool isTurnRunning,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final reduceMotion = reduceMotionOf(context);
    final highContrast = MediaQuery.highContrastOf(context);
    _scheduleCheckPmLockSendError();
    final activeLock = _composerLock() ?? _pmPlanBanner();
    final lock = activeLock?.kind == _ChatLockKind.syncLoading
        ? null
        : activeLock;
    final animDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 220);
    final activeProjectName =
        widget.selectedProject?.name ??
        widget.session?.projectName ??
        'Chưa chọn project';

    final unfocusedBorderColor = highContrast
        ? colorScheme.outline
        : colorScheme.onSurface.withValues(alpha: isDark ? 0.12 : 0.08);
    final focusedBorderColor = highContrast
        ? colorScheme.primary
        : colorScheme.primary.withValues(alpha: 0.55);
    final fieldFillColor = highContrast
        ? colorScheme.surfaceContainerHigh
        : colorScheme.onSurface.withValues(alpha: isDark ? 0.06 : 0.045);
    final fieldBorder = OutlineInputBorder(
      borderRadius: BorderRadius.circular(22),
      borderSide: BorderSide(
        color: unfocusedBorderColor,
        width: highContrast ? 1.1 : 0.7,
      ),
    );
    final focusedBorder = OutlineInputBorder(
      borderRadius: BorderRadius.circular(22),
      borderSide: BorderSide(
        color: focusedBorderColor,
        width: highContrast ? 1.5 : 1.0,
      ),
    );

    final Widget lockBannerSwitcher = AnimatedSwitcher(
      duration: animDuration,
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      transitionBuilder: (child, anim) =>
          reduceMotion ? child : FadeTransition(opacity: anim, child: child),
      child: lock == null
          ? const SizedBox.shrink(key: ValueKey('unlocked'))
          : _buildComposerLockBanner(
              context,
              lock: lock,
              colorScheme: colorScheme,
              textTheme: textTheme,
              isDark: isDark,
              highContrast: highContrast,
            ),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Banner khóa khung chat xuất hiện/biến mất tại chỗ có animation (tôn trọng reduceMotion & tương phản cao).
        // Khi reduceMotion bật, bỏ AnimatedSize để tránh RenderAnimatedSize tự đánh dấu layout với Duration.zero.
        if (reduceMotion)
          lockBannerSwitcher
        else
          AnimatedSize(
            duration: animDuration,
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: lockBannerSwitcher,
          ),
        VoiceComposerBanner(
          controller: _voiceController,
          isMobile: isMobile,
        ),
        if (reduceMotion)
          AnimatedSwitcher(
            duration: Duration.zero,
            child: _isReadingAttachments
                ? _buildReadingAttachmentsRow(colorScheme, textTheme, isMobile)
                : const SizedBox.shrink(key: ValueKey('reading-idle')),
          )
        else
          AnimatedSize(
            duration: animDuration,
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: AnimatedSwitcher(
              duration: animDuration,
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeInCubic,
              transitionBuilder: (child, anim) =>
                  FadeTransition(opacity: anim, child: child),
              child: _isReadingAttachments
                  ? _buildReadingAttachmentsRow(
                      colorScheme,
                      textTheme,
                      isMobile,
                    )
                  : const SizedBox.shrink(key: ValueKey('reading-idle')),
            ),
          ),
        if (_pendingImages.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: _buildPendingImagesStrip(colorScheme, isMobile),
          ),
        RepaintBoundary(
          child: Actions(
            actions: <Type, Action<Intent>>{
              // Ghi đè dán mặc định của TextField để xử lý ảnh trong clipboard
              PasteTextIntent: _ComposerPasteAction(
                () => _handleComposerPaste(),
              ),
            },
            child: Focus(
              onKeyEvent: isMobile ? null : _handleComposerKeyEvent,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final compactControls =
                      isMobile || constraints.maxWidth < 540;
                  // Khóa chỉ khi có lý do chặn thật (đồng bộ, đếm ngược, hẹn giờ).
                  // Đang stream thì vẫn gõ và gửi được: gửi lúc này là gửi chèn vào lượt đang chạy.
                  final composerLocked = _composerBlockReason() != null;
                  final hintText = isTurnRunning
                      ? (compactControls
                            ? 'Nhắn thêm khi đang chạy…'
                            : 'Nhắn thêm để chèn vào lượt đang chạy…')
                      : compactControls
                      ? 'Nhắn cho $activeProjectName...'
                      : 'Ask anything in $activeProjectName, or type / for workflows...';
                  final hintStyle = textTheme.bodyMedium?.copyWith(
                    fontSize: 13.5,
                    color: colorScheme.onSurfaceVariant.withAlpha(155),
                  );
                  final leadingControls = _buildLeadingControls(
                    context,
                    colorScheme,
                    isMobile: isMobile,
                    composerLocked: composerLocked,
                    isTurnRunning: isTurnRunning,
                  );

                  if (compactControls) {
                    return ListenableBuilder(
                      listenable: _inputFocusNode,
                      builder: (context, child) {
                        final hasFocus = _inputFocusNode.hasFocus;
                        return AnimatedContainer(
                          key: const Key('composer-field-frame'),
                          duration: reduceMotionOf(context)
                              ? Duration.zero
                              : const Duration(milliseconds: 140),
                          decoration: BoxDecoration(
                            color: fieldFillColor,
                            borderRadius: BorderRadius.circular(22),
                            border: Border.all(
                              color: hasFocus
                                  ? focusedBorderColor
                                  : unfocusedBorderColor,
                              width: hasFocus ? 1.0 : 0.7,
                            ),
                          ),
                          child: child,
                        );
                      },
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          // Hàng trên: toàn bộ control buttons bên trong khung text field
                          Padding(
                            key: const Key('composer-compact-controls-row'),
                            padding: const EdgeInsets.fromLTRB(4, 2, 4, 0),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                Expanded(
                                  child: SingleChildScrollView(
                                    scrollDirection: Axis.horizontal,
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      crossAxisAlignment:
                                          CrossAxisAlignment.center,
                                      children: leadingControls,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 2),
                                _buildScheduleButton(
                                  colorScheme,
                                  size: isMobile ? 28 : 30,
                                ),
                              ],
                            ),
                          ),
                          // Hàng dưới: ô nhập + chỉ nút đính kèm và nút gửi
                          Padding(
                            key: const Key('composer-compact-input-row'),
                            padding: const EdgeInsets.fromLTRB(10, 0, 4, 4),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Expanded(
                                  child: TextField(
                                    key: const Key('composer-text-field'),
                                    controller: _promptController,
                                    focusNode: _inputFocusNode,
                                    enabled: !composerLocked,
                                    readOnly: composerLocked,
                                    minLines: 1,
                                    maxLines: isMobile ? 4 : 5,
                                    keyboardType: TextInputType.multiline,
                                    autocorrect: false,
                                    enableSuggestions: true,
                                    textInputAction: TextInputAction.newline,
                                    style: textTheme.bodyMedium?.copyWith(
                                      height: 1.32,
                                      fontSize: isMobile ? 13.5 : 14,
                                      color: colorScheme.onSurface,
                                    ),
                                    decoration: InputDecoration(
                                      hintText: hintText,
                                      hintStyle: hintStyle,
                                      filled: false,
                                      isDense: true,
                                      contentPadding:
                                          const EdgeInsets.symmetric(
                                            horizontal: 2,
                                            vertical: 5,
                                          ),
                                      border: InputBorder.none,
                                      enabledBorder: InputBorder.none,
                                      disabledBorder: InputBorder.none,
                                      focusedBorder: InputBorder.none,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 2),
                                _buildAttachButton(colorScheme, size: 30),
                                const SizedBox(width: 2),
                                _buildMicButton(size: 30),
                                const SizedBox(width: 2),
                                _buildSendButton(colorScheme, isTurnRunning),
                              ],
                            ),
                          ),
                        ],
                      ),
                    );
                  }

                  return TextField(
                    key: const Key('composer-text-field'),
                    controller: _promptController,
                    focusNode: _inputFocusNode,
                    // Đang chạy không bị khóa: ô nhập vẫn gõ được (gửi chèn).
                    // Khi có bất kỳ lý do khóa nào (đồng bộ, tải, mất kết nối, đếm ngược): khóa hẳn.
                    enabled: !composerLocked,
                    readOnly: composerLocked,
                    minLines: 1,
                    maxLines: 5,
                    keyboardType: TextInputType.multiline,
                    autocorrect: false,
                    enableSuggestions: true,
                    textInputAction: TextInputAction.newline,
                    style: textTheme.bodyMedium?.copyWith(
                      height: 1.38,
                      fontSize: 14,
                      color: colorScheme.onSurface,
                    ),
                    decoration: InputDecoration(
                      hintText: hintText,
                      hintStyle: hintStyle,
                      filled: true,
                      fillColor: fieldFillColor,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 10,
                      ),
                      border: fieldBorder,
                      enabledBorder: fieldBorder,
                      disabledBorder: fieldBorder,
                      focusedBorder: focusedBorder,
                      prefixIconConstraints: const BoxConstraints(
                        minWidth: 0,
                        minHeight: 36,
                      ),
                      suffixIconConstraints: const BoxConstraints(
                        minWidth: 0,
                        minHeight: 36,
                      ),
                      // Toàn bộ icon nằm trong TextField (quy ước giao diện chat).
                      prefixIcon: Padding(
                        padding: const EdgeInsets.only(left: 4, right: 4),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: leadingControls,
                        ),
                      ),
                      suffixIcon: Padding(
                        padding: const EdgeInsets.only(left: 2, right: 4),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _buildScheduleButton(colorScheme, size: 32),
                            _buildAttachButton(colorScheme, size: 32),
                            _buildMicButton(size: 32),
                            const SizedBox(width: 3),
                            _buildSendButton(colorScheme, isTurnRunning),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// Chip nổi dạng viên thuốc nằm phía trên chatbox (ngoài `chat-dock-island`), căn giữa
  /// theo chiều ngang, chỉ hiển thị khi `_composerLock()` có kind là [syncLoading].
  Widget _buildFloatingSyncLoadingChip(BuildContext context) {
    final lock = _composerLock();
    final loadingLock = lock != null && lock.kind == _ChatLockKind.syncLoading
        ? lock
        : null;
    final reduceMotion = reduceMotionOf(context);
    final animDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 200);

    final Widget child;
    if (loadingLock == null) {
      child = const SizedBox.shrink(key: ValueKey('sync-loading-idle'));
    } else {
      final colorScheme = Theme.of(context).colorScheme;
      final textTheme = Theme.of(context).textTheme;
      final highContrast = MediaQuery.highContrastOf(context);
      final content = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 14,
              height: 14,
              child: ThrottledSpinner(
                key: const Key('composer-blocked-spinner'),
                size: 13,
                strokeWidth: 2,
                color: colorScheme.primary,
              ),
            ),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                loadingLock.reason,
                key: const Key('composer-blocked'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.labelMedium?.copyWith(
                  color: colorScheme.onSurface,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      );
      final Widget chip = highContrast
          ? Container(
              key: const Key('composer-blocked-banner'),
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: colorScheme.primary, width: 1.2),
              ),
              child: content,
            )
          : LiquidGlassPill(
              key: const Key('composer-blocked-banner'),
              cornerRadius: 999,
              shadowBlur: 10.0,
              child: content,
            );
      child = Padding(
        key: ValueKey('floating-loading-${loadingLock.reason}'),
        padding: const EdgeInsets.only(bottom: 8),
        child: Center(child: chip),
      );
    }

    final Widget switcher = AnimatedSwitcher(
      duration: animDuration,
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      transitionBuilder: (child, anim) =>
          reduceMotion ? child : FadeTransition(opacity: anim, child: child),
      child: child,
    );

    if (reduceMotion) return switcher;
    return AnimatedSize(
      duration: animDuration,
      curve: Curves.easeOutCubic,
      alignment: Alignment.bottomCenter,
      child: switcher,
    );
  }

  Widget _buildComposerLockBanner(
    BuildContext context, {
    required _ChatLock lock,
    required ColorScheme colorScheme,
    required TextTheme textTheme,
    required bool isDark,
    required bool highContrast,
  }) {
    final isLoading = lock.kind == _ChatLockKind.syncLoading;
    final isError = lock.kind == _ChatLockKind.syncError;
    final isPmLocked = lock.kind == _ChatLockKind.pmLocked;
    final accent = isError
        ? colorScheme.error
        : isPmLocked
        ? context.status.warning
        : colorScheme.primary;
    final textColor = isError
        ? colorScheme.error
        : isLoading || isPmLocked
        ? colorScheme.onSurface
        : colorScheme.onSurfaceVariant;
    final bgColor = highContrast
        ? colorScheme.surfaceContainerHigh
        : accent.withValues(alpha: isDark ? 0.14 : 0.08);
    final borderColor = highContrast
        ? accent
        : accent.withValues(alpha: isDark ? 0.34 : 0.22);

    final Widget leading = switch (lock.kind) {
      _ChatLockKind.syncLoading => SizedBox(
        width: 15,
        height: 15,
        child: ThrottledSpinner(
          key: const Key('composer-blocked-spinner'),
          size: 14,
          strokeWidth: 2,
          color: accent,
        ),
      ),
      _ChatLockKind.syncError => Icon(
        lock.reason.toLowerCase().contains('mất kết nối')
            ? Icons.cloud_off_rounded
            : Icons.sync_problem_rounded,
        size: 16,
        color: accent,
      ),
      _ChatLockKind.pmLocked => Icon(
        Icons.lock_outline_rounded,
        size: 16,
        color: accent,
      ),
      _ChatLockKind.countdown => Icon(
        Icons.schedule_send_rounded,
        size: 16,
        color: accent,
      ),
    };

    return Padding(
      key: ValueKey('lock-${lock.kind.name}-${lock.reason}-${lock.canRetry}'),
      padding: const EdgeInsets.fromLTRB(4, 2, 4, 6),
      child: Container(
        key: const Key('composer-blocked-banner'),
        padding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: borderColor,
            width: highContrast ? 1.2 : 0.85,
          ),
        ),
        child: Row(
          children: [
            leading,
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                lock.reason,
                key: const Key('composer-blocked'),
                style: textTheme.bodySmall?.copyWith(
                  color: textColor,
                  fontWeight: isLoading || isError || isPmLocked
                      ? FontWeight.w600
                      : FontWeight.w500,
                ),
              ),
            ),
            if (isPmLocked && lock.pmPlanId != null) ...[
              const SizedBox(width: 6),
              _PmCancelPlanButton(
                color: colorScheme.error,
                onCancel: () => _cancelPmPlan(lock.pmPlanId!),
              ),
            ],
            if (lock.canRetry && widget.onRetrySync != null) ...[
              const SizedBox(width: 6),
              TextButton.icon(
                key: const Key('composer-sync-retry-button'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  foregroundColor: accent,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  minimumSize: const Size(0, 28),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: widget.onRetrySync,
                icon: const Icon(Icons.refresh_rounded, size: 15),
                label: const Text(
                  'Thử lại',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _showSlashCommandsPicker(BuildContext context) async {
    if (_isComposerLocked) return;
    final actionToken = _conversationActionToken;
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    final isClaude = _isClaudeCliModel(widget.selectedModel);
    final List<CustomAgentSpec> projectSkills;
    final List<CustomAgentSpec> claudeAgents;
    final List<CustomAgentSpec> claudeCommands;
    if (isClaude) {
      final projectPath =
          widget.session?.projectPath ?? widget.selectedProject?.path ?? '';
      final items =
          await widget.onFetchClaudeExtensions?.call(projectPath) ??
          const <CustomAgentSpec>[];
      if (!context.mounted ||
          !mounted ||
          _isComposerLocked ||
          actionToken != _conversationActionToken) {
        return;
      }
      projectSkills = items.where((s) => s.kind == 'skill').toList();
      claudeAgents = items.where((s) => s.kind == 'agent').toList();
      claudeCommands = items.where((s) => s.kind == 'command').toList();
    } else {
      final sessionCustom = widget.session?.customAgents ?? const [];
      final allCustom = sessionCustom.isNotEmpty
          ? sessionCustom
          : widget.selectedProject?.customAgents ?? const [];
      projectSkills = allCustom.where((s) => s.kind == 'skill').toList();
      claudeAgents = const [];
      claudeCommands = const [];
    }
    final skillSourceLabel = isClaude
        ? 'Kỹ năng Claude Code (.claude/skills)'
        : 'Kỹ năng Dự án & Ecosystem (.agents)';
    // Tool MCP của máy chủ: dùng được cho cả Claude và agy qua cùng một cú pháp `/mcp__<server>__<tool>`
    final mcpTools =
        await widget.onFetchMcpTools?.call() ?? const <CustomAgentSpec>[];
    if (!context.mounted ||
        !mounted ||
        _isComposerLocked ||
        actionToken != _conversationActionToken) {
      return;
    }

    final coreCommands = const [
      (
        cmd: '/plan',
        label: 'Lập kế hoạch chi tiết',
        desc: 'Thiết kế Shared Contract, phân chia tác vụ & chờ duyệt',
        icon: Icons.architecture_rounded,
      ),
      (
        cmd: '/boost',
        label: 'Phân tích chuyên sâu',
        desc: 'Kích hoạt suy luận đa góc nhìn và giải quyết vấn đề phức tạp',
        icon: Icons.bolt_rounded,
      ),
      (
        cmd: '/goal',
        label: 'Tự chủ hoàn thành mục tiêu',
        desc: 'Thực thi không dừng cho đến khi hoàn tất 100% mục tiêu',
        icon: Icons.flag_rounded,
      ),
      (
        cmd: '/compact',
        label: 'Thu gọn ngữ cảnh',
        desc: 'Nén và giải phóng context window cho cuộc hội thoại dài',
        icon: Icons.compress_rounded,
      ),
      (
        cmd: '/learn',
        label: 'Ghi nhớ kinh nghiệm',
        desc: 'Lưu trữ kinh nghiệm và quy tắc xử lý cho các lần sau',
        icon: Icons.menu_book_rounded,
      ),
    ];

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: colorScheme.surfaceContainer,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        String searchQuery = '';
        return StatefulBuilder(
          builder: (modalCtx, setModalState) {
            final query = searchQuery.trim().toLowerCase();

            final filteredCore = coreCommands.where((c) {
              if (query.isEmpty) return true;
              return c.cmd.toLowerCase().contains(query) ||
                  c.label.toLowerCase().contains(query) ||
                  c.desc.toLowerCase().contains(query);
            }).toList();

            bool matchesQuery(CustomAgentSpec s) {
              if (query.isEmpty) return true;
              return s.name.toLowerCase().contains(query) ||
                  s.description.toLowerCase().contains(query);
            }

            final filteredSkills = projectSkills.where(matchesQuery).toList();
            final filteredMcp = mcpTools.where(matchesQuery).toList();
            final filteredAgents = claudeAgents.where(matchesQuery).toList();
            final filteredCommands = claudeCommands
                .where(matchesQuery)
                .toList();

            return DraggableScrollableSheet(
              initialChildSize: 0.65,
              minChildSize: 0.40,
              maxChildSize: 0.90,
              expand: false,
              builder: (context, scrollController) {
                return Column(
                  children: [
                    Center(
                      child: Container(
                        margin: const EdgeInsets.only(top: 10, bottom: 6),
                        width: 36,
                        height: 4,
                        decoration: BoxDecoration(
                          color: colorScheme.outlineVariant,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                      child: Row(
                        children: [
                          Icon(
                            Icons.terminal_rounded,
                            size: 20,
                            color: context.scheme.tertiary,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Slash Workflows & Kỹ Năng (/skill)',
                              style: textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.close_rounded),
                            onPressed: () => Navigator.of(ctx).pop(),
                            tooltip: 'Đóng',
                          ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                      child: TextField(
                        onChanged: (val) {
                          setModalState(() {
                            searchQuery = val;
                          });
                        },
                        style: textTheme.bodyMedium,
                        decoration: InputDecoration(
                          hintText: 'Tìm kiếm lệnh hoặc kỹ năng...',
                          prefixIcon: const Icon(
                            Icons.search_rounded,
                            size: 18,
                          ),
                          isDense: true,
                          filled: true,
                          fillColor: colorScheme.surfaceContainerHighest
                              .withAlpha(120),
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(
                              color: colorScheme.outlineVariant.withAlpha(60),
                            ),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(
                              color: colorScheme.outlineVariant.withAlpha(60),
                            ),
                          ),
                        ),
                      ),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: ListView(
                        controller: scrollController,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 8,
                        ),
                        children: [
                          if (filteredMcp.isNotEmpty)
                            ..._buildMcpServerGroups(
                              ctx,
                              items: filteredMcp,
                              searching: searchQuery.trim().isNotEmpty,
                              actionToken: actionToken,
                            ),
                          if (filteredSkills.isNotEmpty)
                            ..._buildSlashGroup(
                              ctx,
                              title: skillSourceLabel,
                              icon: Icons.auto_awesome_rounded,
                              color: context.scheme.tertiary,
                              itemIcon: Icons.auto_awesome_rounded,
                              items: filteredSkills,
                              tokenOf: (s) => '/${s.name}',
                              actionToken: actionToken,
                            ),
                          if (filteredAgents.isNotEmpty)
                            ..._buildSlashGroup(
                              ctx,
                              title: 'Sub-agents Claude Code (.claude/agents)',
                              icon: Icons.smart_toy_rounded,
                              color: context.status.success,
                              itemIcon: Icons.smart_toy_outlined,
                              items: filteredAgents,
                              tokenOf: (s) => '@agent-${s.name}',
                              actionToken: actionToken,
                            ),
                          if (filteredCommands.isNotEmpty)
                            ..._buildSlashGroup(
                              ctx,
                              title: 'Lệnh Claude Code (.claude/commands)',
                              icon: Icons.terminal_rounded,
                              color: colorScheme.secondary,
                              itemIcon: Icons.code_rounded,
                              items: filteredCommands,
                              tokenOf: (s) => '/${s.name}',
                              actionToken: actionToken,
                            ),
                          if (filteredCore.isNotEmpty) ...[
                            Padding(
                              padding: const EdgeInsets.only(top: 6, bottom: 6),
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.tune_rounded,
                                    size: 14,
                                    color: colorScheme.primary,
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    'Workflows Điều Phối (Core)',
                                    style: textTheme.labelSmall?.copyWith(
                                      fontWeight: FontWeight.w800,
                                      color: colorScheme.primary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            for (final c in filteredCore)
                              InkWell(
                                borderRadius: BorderRadius.circular(10),
                                onTap: () {
                                  Navigator.of(ctx).pop();
                                  _insertSlashCommand(
                                    '${c.cmd} ',
                                    actionToken: actionToken,
                                  );
                                },
                                child: Container(
                                  margin: const EdgeInsets.only(bottom: 6),
                                  padding: const EdgeInsets.all(10),
                                  decoration: BoxDecoration(
                                    color: colorScheme.surfaceContainerHigh,
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                      color: colorScheme.outlineVariant
                                          .withAlpha(60),
                                    ),
                                  ),
                                  child: Row(
                                    children: [
                                      Container(
                                        padding: const EdgeInsets.all(6),
                                        decoration: BoxDecoration(
                                          color: colorScheme.primary.withAlpha(
                                            25,
                                          ),
                                          borderRadius: BorderRadius.circular(
                                            8,
                                          ),
                                        ),
                                        child: Icon(
                                          c.icon,
                                          size: 16,
                                          color: colorScheme.primary,
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Row(
                                              children: [
                                                Text(
                                                  c.cmd,
                                                  style: textTheme.labelLarge
                                                      ?.copyWith(
                                                        fontWeight:
                                                            FontWeight.w700,
                                                        color:
                                                            colorScheme.primary,
                                                      ),
                                                ),
                                                const SizedBox(width: 6),
                                                Text(
                                                  '— ${c.label}',
                                                  style: textTheme.labelMedium
                                                      ?.copyWith(
                                                        fontWeight:
                                                            FontWeight.w600,
                                                      ),
                                                ),
                                              ],
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              c.desc,
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                              style: textTheme.bodySmall
                                                  ?.copyWith(
                                                    color: colorScheme
                                                        .onSurfaceVariant,
                                                    fontSize: 11,
                                                  ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Icon(
                                        Icons.add_rounded,
                                        size: 16,
                                        color: colorScheme.onSurfaceVariant
                                            .withAlpha(140),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                          ],
                          if (filteredSkills.isEmpty &&
                              filteredAgents.isEmpty &&
                              filteredCommands.isEmpty &&
                              filteredCore.isEmpty)
                            Padding(
                              padding: const EdgeInsets.all(32),
                              child: Center(
                                child: Text(
                                  'Không tìm thấy lệnh hoặc kỹ năng phù hợp với "$searchQuery"',
                                  style: textTheme.bodySmall?.copyWith(
                                    color: colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                );
              },
            );
          },
        );
      },
    );
  }

  List<Widget> _buildSlashGroup(
    BuildContext sheetCtx, {
    required String title,
    required IconData icon,
    required Color color,
    required IconData itemIcon,
    required List<CustomAgentSpec> items,
    required String Function(CustomAgentSpec spec) tokenOf,
    required int actionToken,
  }) {
    final colorScheme = Theme.of(sheetCtx).colorScheme;
    final textTheme = Theme.of(sheetCtx).textTheme;
    return [
      Padding(
        padding: const EdgeInsets.only(top: 6, bottom: 6),
        child: Row(
          children: [
            Icon(icon, size: 14, color: color),
            const SizedBox(width: 6),
            Text(
              title,
              style: textTheme.labelSmall?.copyWith(
                fontWeight: FontWeight.w800,
                color: color,
              ),
            ),
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: color.withAlpha(30),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                '${items.length}',
                style: TextStyle(
                  fontSize: 9.5,
                  fontWeight: FontWeight.w700,
                  color: color,
                ),
              ),
            ),
          ],
        ),
      ),
      for (final s in items)
        _buildSlashItemTile(
          sheetCtx,
          spec: s,
          token: tokenOf(s),
          color: color,
          itemIcon: itemIcon,
          colorScheme: colorScheme,
          textTheme: textTheme,
          actionToken: actionToken,
        ),
      const SizedBox(height: 8),
    ];
  }

  Widget _buildSlashItemTile(
    BuildContext sheetCtx, {
    required CustomAgentSpec spec,
    required String token,
    required Color color,
    required IconData itemIcon,
    required ColorScheme colorScheme,
    required TextTheme textTheme,
    required int actionToken,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () {
        Navigator.of(sheetCtx).pop();
        _insertSlashCommand('$token ', actionToken: actionToken);
      },
      child: Container(
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: colorScheme.outlineVariant.withAlpha(60)),
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                color: color.withAlpha(25),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(itemIcon, size: 16, color: color),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    token,
                    style: textTheme.labelLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: color,
                    ),
                  ),
                  if (spec.description.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      spec.description,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                        fontSize: 11,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 6),
            Icon(
              Icons.add_rounded,
              size: 16,
              color: colorScheme.onSurfaceVariant.withAlpha(140),
            ),
          ],
        ),
      ),
    );
  }

  /// Gom tool MCP theo máy chủ trong bảng `/` (widget [McpToolGroupsSection]).
  List<Widget> _buildMcpServerGroups(
    BuildContext sheetCtx, {
    required List<CustomAgentSpec> items,
    required bool searching,
    required int actionToken,
  }) {
    return [
      McpToolGroupsSection(
        items: items,
        searching: searching,
        onSelect: (spec) {
          Navigator.of(sheetCtx).pop();
          _insertSlashCommand('/${spec.name} ', actionToken: actionToken);
        },
      ),
      const SizedBox(height: 8),
    ];
  }

  void _insertSlashCommand(String cmd, {int? actionToken}) {
    if (!mounted ||
        _isComposerLocked ||
        (actionToken != null && actionToken != _conversationActionToken)) {
      return;
    }
    final text = _promptController.text;
    if (text.startsWith('/')) {
      final firstSpace = text.indexOf(' ');
      if (firstSpace != -1) {
        _promptController.text = '$cmd${text.substring(firstSpace + 1)}';
      } else {
        _promptController.text = cmd;
      }
    } else {
      _promptController.text = '$cmd$text';
    }
    _promptController.selection = TextSelection.fromPosition(
      TextPosition(offset: _promptController.text.length),
    );
    _inputFocusNode.requestFocus();
  }
}
