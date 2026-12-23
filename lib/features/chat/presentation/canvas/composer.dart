part of '../chat_canvas_view.dart';

/// Giới hạn ảnh đính kèm, khớp với server (`server/src/chat/attachments.rs`)
const int _kMaxComposerImages = 6;
const int _kMaxComposerImageBytes = 20 * 1024 * 1024;

/// Thay hành động dán của TextField: gọi [_onPaste] (xử lý ảnh hoặc text).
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

  /// Máy phụ (bridge peer) mất kết nối.
  peerBlocked,

  /// Kế hoạch PM của chuỗi conversation đang chạy.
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
  });

  final _ChatLockKind kind;
  final String reason;
  final bool canRetry;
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

  /// Lý do khóa khung chat: đồng bộ/tải, peer mất kết nối, lịch gửi lại (retry) đang đếm ngược,
  /// hoặc conversation đang có tin hẹn giờ chờ gửi. Null nếu được nhắn bình thường.
  /// Hủy (hoặc gửi ngay, hoặc tin đã gửi) thì khung mở lại.
  _ChatLock? _composerLock() {
    final syncLock = _syncInteractionLock();
    if (syncLock != null) return syncLock;
    final peer = widget.blockedReason?.trim();
    if (peer != null && peer.isNotEmpty) {
      return _ChatLock(kind: _ChatLockKind.peerBlocked, reason: peer);
    }
    final sid = widget.session?.id;
    if (sid == null || sid.isEmpty) return null;
    final pmLock = _pmLockForSession(sid);
    if (pmLock != null) {
      return _ChatLock(
        kind: _ChatLockKind.pmLocked,
        reason: pmLockReason(pmLock.completed, pmLock.total),
      );
    }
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
      if (matches &&
          plan.isChatLocking &&
          !unlockedIds.contains(plan.planId)) {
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
      SnackBar(
        content: Text(message),
        backgroundColor: context.scheme.error,
      ),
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
      return 'Hẹn giờ chưa hỗ trợ ảnh đính kèm: bỏ ảnh hoặc gửi ngay';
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

  /// Chọn ảnh từ máy (desktop: hộp thoại file; iOS: Thư viện Ảnh; Android: trình chọn file/ảnh của hệ thống)
  Future<void> _pickComposerImages() async {
    if (widget.isSending || _isComposerLocked) return;
    final actionToken = _conversationActionToken;
    final startDraftKey = _draftKey(widget);
    final remaining = _kMaxComposerImages - _pendingImages.length;
    if (remaining <= 0) {
      _showComposerNotice('Tối đa $_kMaxComposerImages ảnh cho mỗi tin nhắn');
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
        _isComposerLocked) {
      return;
    }

    final picked = <ChatImageAttachment>[];
    String? problem;
    for (final file in files) {
      if (picked.length >= remaining) {
        problem = 'Chỉ thêm tối đa $_kMaxComposerImages ảnh cho mỗi tin nhắn';
        break;
      }
      final mime = _imageMimeFor(file.extension);
      if (mime == null) {
        problem = '${file.name}: chỉ hỗ trợ PNG, JPEG, WebP';
        continue;
      }
      final size = await file.length();
      if (size != null && size > _kMaxComposerImageBytes) {
        problem = '${file.name}: vượt quá 20 MB';
        continue;
      }
      final bytes = await file.readAsBytes();
      if (bytes.length > _kMaxComposerImageBytes) {
        problem = '${file.name}: vượt quá 20 MB';
        continue;
      }
      picked.add(
        ChatImageAttachment(name: file.name, mimeType: mime, bytes: bytes),
      );
    }
    if (!mounted ||
        actionToken != _conversationActionToken ||
        _draftKey(widget) != startDraftKey ||
        _isComposerLocked) {
      return;
    }
    if (picked.isNotEmpty) {
      _applyState(() => _pendingImages = [..._pendingImages, ...picked]);
    }
    if (problem != null) _showComposerNotice(problem);
  }

  static String? _imageMimeFor(String? extension) {
    switch (extension?.toLowerCase()) {
      case 'png':
        return 'image/png';
      case 'jpg':
      case 'jpeg':
        return 'image/jpeg';
      case 'webp':
        return 'image/webp';
      default:
        return null;
    }
  }

  /// Dải ảnh đang chờ gửi, mỗi ảnh có nút bỏ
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
            final image = _pendingImages[index];
            return Stack(
              clipBehavior: Clip.none,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(10),
                  child: Image.memory(
                    image.bytes,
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
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () {
                        if (_isComposerLocked) return;
                        _applyState(() {
                          _pendingImages = [..._pendingImages]..removeAt(index);
                        });
                      },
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

  /// Ctrl+V / Cmd+V (và menu dán trên mobile). Clipboard có ảnh (ảnh copy hoặc
  /// ảnh chụp màn hình) thì đính kèm ảnh; không có thì dán text vào vị trí con trỏ.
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
    if (_pendingImages.length >= _kMaxComposerImages) {
      _showComposerNotice('Tối đa $_kMaxComposerImages ảnh cho mỗi tin nhắn');
      return;
    }
    if (image.bytes.length > _kMaxComposerImageBytes) {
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
      onPressed: widget.isSending || _composerBlockReason() != null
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

  List<Widget> _buildLeadingControls(
    BuildContext context,
    ColorScheme colorScheme, {
    required bool isMobile,
    required bool compactControls,
    required bool composerLocked,
    required bool isTurnRunning,
    required String activeProjectName,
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
                widget.permissionModeRepository ?? AppDependencies.permissionMode,
            connectEvents: widget.connectEvents,
          ),
        ),
      if (widget.session != null && widget.session!.id.isNotEmpty)
        _lockInteractiveArea(
          locked: composerLocked || isTurnRunning,
          child: PmModeChip(
            serverAddress: widget.serverBaseUrl,
            conversationId: widget.session!.id,
            repository: widget.pmPlansRepository,
            connectEvents: widget.connectEvents,
            onStatusChanged: (status) =>
                _handlePmModeStatusChanged(widget.session!.id, status),
          ),
        ),
      // Màn hẹp / chia đôi: menu gọn project/agent; màn rộng: hai pill đầy đủ
      if (compactControls)
        _buildCompactContextMenuButton(context, colorScheme, activeProjectName)
      else ...[
        _buildProjectSelectorPill(context, colorScheme, activeProjectName),
        const SizedBox(width: 4),
        _buildAgentSelectorPill(context, colorScheme),
      ],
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
    final lock = _composerLock();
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
                  // Khóa chỉ khi có lý do chặn thật (peer mất kết nối, đếm ngược, hẹn giờ).
                  // Đang stream thì vẫn gõ và gửi được: gửi lúc này là gửi chèn vào lượt đang chạy.
                  final composerLocked = _composerBlockReason() != null;
                  final continuingViaBridge =
                      isPeerModel(widget.selectedModel) &&
                      !widget.isPeerSession &&
                      widget.session != null &&
                      !widget.isNewConversationMode;
                  final peerLabel = widget.peerHost.trim().isEmpty
                      ? 'máy phụ'
                      : widget.peerHost.trim();
                  final hintText = continuingViaBridge
                      ? 'Tiếp tục trên $peerLabel...'
                      : isTurnRunning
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
                    compactControls: compactControls,
                    composerLocked: composerLocked,
                    isTurnRunning: isTurnRunning,
                    activeProjectName: activeProjectName,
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
                    // Khi có bất kỳ lý do khóa nào (đồng bộ, tải, mất kết nối, đếm ngược, peer): khóa hẳn.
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

  Widget _buildComposerLockBanner(
    BuildContext context, {
    required _ChatLock lock,
    required ColorScheme colorScheme,
    required TextTheme textTheme,
    required bool isDark,
    required bool highContrast,
  }) {
    final isLoading = lock.kind == _ChatLockKind.syncLoading;
    final isError =
        lock.kind == _ChatLockKind.syncError ||
        lock.kind == _ChatLockKind.peerBlocked;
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
      _ChatLockKind.peerBlocked => Icon(
        Icons.cloud_off_rounded,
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

  Widget _buildProjectSelectorPill(
    BuildContext context,
    ColorScheme colorScheme,
    String activeProjectName,
  ) {
    final locked = _isComposerLocked;
    return Opacity(
      opacity: locked ? 0.55 : 1.0,
      child: PopupMenuButton<dynamic>(
        enabled: !locked,
        tooltip: 'Chọn Project Workspace',
        onOpened: () => _openedMenuToken = _conversationActionToken,
        onSelected: (val) {
          if (_isComposerLocked ||
              _openedMenuToken != _conversationActionToken) {
            return;
          }
          if (val is ProjectWorkspace) {
            widget.onSelectProject(val);
          } else if (val == '__create_project__') {
            widget.onOpenCreateProject?.call();
          }
        },
        itemBuilder: (ctx) => [
          if (widget.onOpenCreateProject != null)
            PopupMenuItem<String>(
              value: '__create_project__',
              child: Row(
                children: [
                  Icon(
                    Icons.create_new_folder_outlined,
                    size: 16,
                    color: colorScheme.primary,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '+ Tạo Project mới',
                    style: TextStyle(
                      fontWeight: FontWeight.w700,
                      color: colorScheme.primary,
                    ),
                  ),
                ],
              ),
            ),
          for (final p in widget.projects)
            PopupMenuItem<ProjectWorkspace>(
              value: p,
              child: Row(
                children: [
                  Icon(
                    Icons.folder_outlined,
                    size: 16,
                    color: p.name == activeProjectName
                        ? colorScheme.primary
                        : colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      p.name,
                      style: TextStyle(
                        fontWeight: p.name == activeProjectName
                            ? FontWeight.w700
                            : FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
        child: _ComposerPill(
          icon: Icons.folder_outlined,
          label: activeProjectName,
          hasDropdown: true,
          colorScheme: colorScheme,
        ),
      ),
    );
  }

  Widget _buildAgentSelectorPill(
    BuildContext context,
    ColorScheme colorScheme,
  ) {
    final effectiveAgents =
        (widget.session != null && widget.session!.availableAgents.isNotEmpty)
        ? widget.session!.availableAgents
        : (widget.selectedProject != null &&
              widget.selectedProject!.availableAgents.isNotEmpty)
        ? widget.selectedProject!.availableAgents
        : widget.availableAgents;
    final locked = _isComposerLocked;
    return Opacity(
      opacity: locked ? 0.55 : 1.0,
      child: PopupMenuButton<String>(
        enabled: !locked,
        tooltip: 'Chọn Agent',
        onOpened: () => _openedMenuToken = _conversationActionToken,
        onSelected: (agent) {
          if (_isComposerLocked ||
              _openedMenuToken != _conversationActionToken) {
            return;
          }
          widget.onSelectAgent(agent);
        },
        itemBuilder: (ctx) => [
          for (final a in effectiveAgents)
            PopupMenuItem<String>(
              value: a,
              child: Text(
                a,
                style: TextStyle(
                  fontWeight: a == widget.selectedAgent
                      ? FontWeight.w700
                      : FontWeight.w500,
                ),
              ),
            ),
        ],
        child: _ComposerPill(
          icon: Icons.smart_toy_outlined,
          label: widget.selectedAgent,
          hasDropdown: true,
          colorScheme: colorScheme,
        ),
      ),
    );
  }

  Widget _buildCompactContextMenuButton(
    BuildContext context,
    ColorScheme colorScheme,
    String activeProjectName,
  ) {
    final effectiveAgents =
        (widget.session != null && widget.session!.availableAgents.isNotEmpty)
        ? widget.session!.availableAgents
        : (widget.selectedProject != null &&
              widget.selectedProject!.availableAgents.isNotEmpty)
        ? widget.selectedProject!.availableAgents
        : widget.availableAgents;
    final locked = _isComposerLocked;
    return Opacity(
      opacity: locked ? 0.55 : 1.0,
      child: PopupMenuButton<Object>(
        enabled: !locked,
        tooltip:
            'Project ($activeProjectName) • Agent (${widget.selectedAgent})',
        borderRadius: BorderRadius.circular(16),
        onOpened: () => _openedMenuToken = _conversationActionToken,
        child: SizedBox(
          width: 32,
          height: 32,
          child: Center(
            child: Icon(
              Icons.tune_rounded,
              size: 18,
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        onSelected: (val) {
          if (_isComposerLocked ||
              _openedMenuToken != _conversationActionToken) {
            return;
          }
          if (val is ProjectWorkspace) {
            widget.onSelectProject(val);
          } else if (val == '__create_project__') {
            widget.onOpenCreateProject?.call();
          } else if (val is String && val.startsWith('__agent__:')) {
            widget.onSelectAgent(val.substring('__agent__:'.length));
          }
        },
        itemBuilder: (ctx) => [
          PopupMenuItem<Object>(
            enabled: false,
            height: 28,
            child: Text(
              'PROJECT ($activeProjectName)',
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w800,
                color: colorScheme.primary,
              ),
            ),
          ),
          if (widget.onOpenCreateProject != null)
            PopupMenuItem<Object>(
              value: '__create_project__',
              child: Text(
                '+ Tạo Project mới',
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  color: colorScheme.primary,
                ),
              ),
            ),
          for (final p in widget.projects)
            PopupMenuItem<Object>(
              value: p,
              child: Row(
                children: [
                  Icon(
                    p.name == activeProjectName
                        ? Icons.check_rounded
                        : Icons.folder_outlined,
                    size: 15,
                    color: p.name == activeProjectName
                        ? colorScheme.primary
                        : colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 8),
                  Expanded(child: Text(p.name)),
                ],
              ),
            ),
          const PopupMenuDivider(),
          PopupMenuItem<Object>(
            enabled: false,
            height: 28,
            child: Text(
              'AGENT (${widget.selectedAgent})',
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w800,
                color: colorScheme.primary,
              ),
            ),
          ),
          for (final a in effectiveAgents)
            PopupMenuItem<Object>(
              value: '__agent__:$a',
              child: Row(
                children: [
                  Icon(
                    a == widget.selectedAgent
                        ? Icons.check_rounded
                        : Icons.smart_toy_outlined,
                    size: 15,
                    color: a == widget.selectedAgent
                        ? colorScheme.primary
                        : colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 8),
                  Expanded(child: Text(a)),
                ],
              ),
            ),
        ],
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
