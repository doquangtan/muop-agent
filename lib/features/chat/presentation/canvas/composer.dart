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

extension _CanvasExtComposer on _ChatCanvasViewState {
  /// Lý do khóa khung chat: peer mất kết nối, lịch gửi lại (retry) đang đếm ngược,
  /// hoặc conversation đang có tin hẹn giờ chờ gửi. Null nếu được nhắn bình thường.
  /// Hủy (hoặc gửi ngay, hoặc tin đã gửi) thì khung mở lại.
  String? _composerBlockReason() {
    final peer = widget.blockedReason;
    if (peer != null) return peer;
    final sid = widget.session?.id;
    if (sid == null || sid.isEmpty) return null;
    final retry = widget.pendingRetry;
    if (retry != null && retry.conversationId == sid) {
      if (retry.sending) return 'Đang gửi lại tin nhắn, vui lòng chờ.';
      return 'Đang chờ tự gửi lại lúc ${formatScheduleTime(retry.retryAt)}. '
          'Hủy hoặc gửi ngay để nhắn tiếp.';
    }
    final pending = widget.pendingSchedules
        .where((s) => s.conversationId == sid)
        .toList();
    if (pending.isEmpty) return null;
    final first = pending.reduce((a, b) => a.runAt.isBefore(b.runAt) ? a : b);
    return 'Đang hẹn giờ gửi lúc ${formatScheduleTime(first.runAt)}. '
        'Hủy hẹn giờ để nhắn tiếp.';
  }

  /// Khung chat đang bị khóa vì đếm ngược (không phải peer mất kết nối)
  bool get _composerLockedByCountdown =>
      widget.blockedReason == null && _composerBlockReason() != null;

  void _handleSend() {
    final text = _promptController.text.trim();
    final images = _pendingImages;
    final blocked = _composerBlockReason();
    if (blocked != null) {
      // Khung chat bị khóa: giữ nguyên nội dung đang soạn, chỉ báo lý do
      _showComposerNotice(blocked);
      return;
    }
    if ((text.isEmpty && images.isEmpty) || widget.isSending) return;
    _promptController.clear();
    _applyState(() {
      _pendingImages = const [];
    });
    widget.onSendMessage(text, images);
    Future.delayed(const Duration(milliseconds: 100), () {
      _scrollToBottom(animated: true);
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
    final text = _promptController.text.trim();
    final reason = _scheduleBlockReason(text);
    if (reason != null) {
      _showComposerNotice(reason);
      return;
    }
    final seconds = await showScheduleSendSheet(context: context);
    if (!mounted || seconds == null) return;
    if (seconds == 0) {
      _handleSend();
      return;
    }
    final schedule = widget.onScheduleSend;
    if (schedule == null) return;
    // Giữ nguyên nội dung cho tới khi máy chủ xác nhận; trong lúc chờ thanh ghim hiện "đang đặt lịch"
    final result = await schedule(text, seconds);
    if (!mounted) return;
    if (result.ok) {
      // Chỉ xóa nếu người dùng chưa gõ thêm gì trong lúc chờ
      if (_promptController.text.trim() == text) _promptController.clear();
    } else {
      _showComposerNotice(result.message);
    }
  }

  Future<void> _cancelSchedule(ScheduledSend schedule) async {
    final cancel = widget.onCancelSchedule;
    if (cancel == null) return;
    final ok = await cancel(schedule.id);
    // Hủy xong mới trả nội dung lại ô nhập (nếu đang trống). Lỗi do dashboard báo.
    if (!mounted || !ok) return;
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
    if (!mounted || files.isEmpty) return;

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
    if (!mounted) return;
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
                Positioned(
                  top: -6,
                  right: -6,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => _applyState(() {
                      _pendingImages = [..._pendingImages]..removeAt(index);
                    }),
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
    if (_composerBlockReason() != null) return;
    ChatImageAttachment? image;
    try {
      image = await clipboardImageReader();
    } catch (_) {
      image = null;
    }
    if (!mounted) return;
    if (image != null) {
      _attachPastedImage(image);
      return;
    }
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (!mounted || text == null || text.isEmpty) return;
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

  /// [3] KHUNG NHẬP CHAT GỌN KIỂU TELEGRAM LIQUID GLASS — Toàn bộ icon nằm trong TextField
  Widget _buildAntigravityComposer(
    BuildContext context,
    bool isMobile,
    bool isTurnRunning,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final activeProjectName =
        widget.selectedProject?.name ??
        widget.session?.projectName ??
        'Chưa chọn project';

    final fieldBorder = OutlineInputBorder(
      borderRadius: BorderRadius.circular(22),
      borderSide: BorderSide(
        color: colorScheme.onSurface.withValues(alpha: isDark ? 0.12 : 0.08),
        width: 0.7,
      ),
    );
    final focusedBorder = OutlineInputBorder(
      borderRadius: BorderRadius.circular(22),
      borderSide: BorderSide(
        color: colorScheme.primary.withValues(alpha: 0.55),
        width: 1.0,
      ),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Banner khóa khung chat xuất hiện/biến mất có animation, không giật
        AnimatedSize(
          duration: const Duration(milliseconds: 240),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 240),
            transitionBuilder: (child, anim) =>
                FadeTransition(opacity: anim, child: child),
            child: switch (_composerBlockReason()) {
              final reason? => Padding(
                key: ValueKey('lock-$reason'),
                padding: const EdgeInsets.fromLTRB(10, 4, 10, 4),
                child: Row(
                  children: [
                    Icon(
                      _composerLockedByCountdown
                          ? Icons.schedule_send_rounded
                          : Icons.cloud_off_rounded,
                      size: 16,
                      color: _composerLockedByCountdown
                          ? colorScheme.primary
                          : colorScheme.error,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        reason,
                        key: const Key('composer-blocked'),
                        style: textTheme.bodySmall?.copyWith(
                          color: _composerLockedByCountdown
                              ? colorScheme.onSurfaceVariant
                              : colorScheme.error,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              null => const SizedBox.shrink(key: ValueKey('unlocked')),
            },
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
                  final composerLocked =
                      _composerBlockReason() != null || isTurnRunning;
                  final continuingViaBridge =
                      isPeerModel(widget.selectedModel) &&
                      !widget.isPeerSession &&
                      widget.session != null &&
                      !widget.isNewConversationMode;
                  final peerLabel = widget.peerHost.trim().isEmpty
                      ? 'máy phụ'
                      : widget.peerHost.trim();
                  return TextField(
                    key: const Key('composer-text-field'),
                    controller: _promptController,
                    focusNode: _inputFocusNode,
                    // Đang chạy: khung nhập vẫn hiện nhưng khóa (không ẩn); nút gửi là nút dừng.
                    // Khi đang chạy không tắt field (enabled=false): TextField bọc decoration (icon trong
                    // khung, gồm nút dừng) bằng IgnorePointer khi bị tắt, làm nút dừng không bấm được.
                    // Khi đang chạy thì chỉ đọc (readOnly) để icon vẫn bấm được.
                    enabled: _composerBlockReason() == null || isTurnRunning,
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
                      hintText: continuingViaBridge
                          ? 'Tiếp tục với model trên $peerLabel...'
                          : compactControls
                          ? 'Nhắn cho $activeProjectName...'
                          : 'Ask anything in $activeProjectName, or type / for workflows...',
                      hintStyle: textTheme.bodyMedium?.copyWith(
                        fontSize: 13.5,
                        color: colorScheme.onSurfaceVariant.withAlpha(155),
                      ),
                      filled: true,
                      fillColor: colorScheme.onSurface.withValues(
                        alpha: isDark ? 0.06 : 0.045,
                      ),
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
                          children: [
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
                              size: isMobile ? 28 : 32,
                            ),
                            // Quyền dùng tool (hỏi / toàn quyền) của provider đang chọn, ngay trong khung chat
                            if (permissionProviderOf(widget.selectedModel)
                                case final provider?)
                              IgnorePointer(
                                ignoring: composerLocked,
                                child: PermissionModeChip(
                                  serverAddress: widget.serverBaseUrl,
                                  provider: provider,
                                  repository: AppDependencies.permissionMode,
                                ),
                              ),
                            // Màn hẹp / chia đôi: menu gọn project/agent; màn rộng: hai pill đầy đủ
                            if (compactControls)
                              _buildCompactContextMenuButton(
                                context,
                                colorScheme,
                                activeProjectName,
                              )
                            else ...[
                              _buildProjectSelectorPill(
                                context,
                                colorScheme,
                                activeProjectName,
                              ),
                              const SizedBox(width: 4),
                              _buildAgentSelectorPill(context, colorScheme),
                            ],
                          ],
                        ),
                      ),
                      suffixIcon: Padding(
                        padding: const EdgeInsets.only(left: 2, right: 4),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _compactFieldIconButton(
                              tooltip: 'Hẹn giờ gửi',
                              onPressed: _composerBlockReason() != null
                                  ? null
                                  : _openScheduleSheet,
                              icon: Icon(
                                Icons.schedule_send_rounded,
                                size: 18,
                                color: colorScheme.onSurfaceVariant,
                              ),
                              size: isMobile ? 28 : 32,
                            ),
                            // Nút đính kèm ảnh nằm trong TextField
                            _compactFieldIconButton(
                              tooltip: _pendingImages.isEmpty
                                  ? 'Đính kèm ảnh'
                                  : 'Đính kèm ảnh (${_pendingImages.length})',
                              onPressed:
                                  widget.isSending ||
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
                              size: isMobile ? 28 : 32,
                            ),
                            const SizedBox(width: 3),
                            // Đang chạy: nút gửi thành nút dừng, quanh nút có vòng quay (cùng widget spinner dùng chung)
                            SizedBox(
                              width: 32,
                              height: 32,
                              child: Stack(
                                clipBehavior: Clip.none,
                                alignment: Alignment.center,
                                children: [
                                  if (isTurnRunning)
                                    ThrottledSpinner(
                                      key: const Key('composer-stop-spinner'),
                                      size: 38,
                                      strokeWidth: 2,
                                      color: colorScheme.error,
                                    ),
                                  if (isTurnRunning)
                                    IconButton.filledTonal(
                                      key: const Key('composer-stop-button'),
                                      tooltip: 'Dừng lượt chạy (Stop)',
                                      onPressed: widget.onStopTurn,
                                      style: IconButton.styleFrom(
                                        backgroundColor: colorScheme.error
                                            .withAlpha(45),
                                        foregroundColor: colorScheme.error,
                                        minimumSize: const Size(32, 32),
                                        maximumSize: const Size(32, 32),
                                        shape: const CircleBorder(),
                                        padding: EdgeInsets.zero,
                                        tapTargetSize:
                                            MaterialTapTargetSize.shrinkWrap,
                                      ),
                                      icon: const Icon(
                                        Icons.stop_rounded,
                                        size: 17,
                                      ),
                                    )
                                  else
                                    IconButton.filled(
                                      key: const Key('composer-send-button'),
                                      tooltip: 'Gửi tin nhắn (Enter)',
                                      onPressed: _composerBlockReason() != null
                                          ? null
                                          : _handleSend,
                                      style: IconButton.styleFrom(
                                        backgroundColor: colorScheme.primary,
                                        foregroundColor: colorScheme.onPrimary,
                                        minimumSize: const Size(32, 32),
                                        maximumSize: const Size(32, 32),
                                        shape: const CircleBorder(),
                                        padding: EdgeInsets.zero,
                                        tapTargetSize:
                                            MaterialTapTargetSize.shrinkWrap,
                                      ),
                                      icon: const Icon(
                                        Icons.arrow_upward_rounded,
                                        size: 17,
                                      ),
                                    ),
                                ],
                              ),
                            ),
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

  Widget _buildProjectSelectorPill(
    BuildContext context,
    ColorScheme colorScheme,
    String activeProjectName,
  ) {
    return PopupMenuButton<dynamic>(
      enabled: _composerBlockReason() == null,
      tooltip: 'Chọn Project Workspace',
      onSelected: (val) {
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
    return PopupMenuButton<String>(
      enabled: _composerBlockReason() == null,
      tooltip: 'Chọn Agent',
      onSelected: widget.onSelectAgent,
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
    return PopupMenuButton<Object>(
      enabled: _composerBlockReason() == null,
      tooltip: 'Project ($activeProjectName) • Agent (${widget.selectedAgent})',
      borderRadius: BorderRadius.circular(16),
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
    );
  }

  Future<void> _showSlashCommandsPicker(BuildContext context) async {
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
      if (!context.mounted) return;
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
    if (!context.mounted) return;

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
                            ..._buildSlashGroup(
                              ctx,
                              title: 'Công cụ MCP (muop-agent)',
                              icon: Icons.hub_rounded,
                              color: colorScheme.primary,
                              itemIcon: Icons.extension_rounded,
                              items: filteredMcp,
                              tokenOf: (s) => '/${s.name}',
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
                                  _insertSlashCommand('${c.cmd} ');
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
        InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: () {
            Navigator.of(sheetCtx).pop();
            _insertSlashCommand('${tokenOf(s)} ');
          },
          child: Container(
            margin: const EdgeInsets.only(bottom: 6),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerHigh,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: colorScheme.outlineVariant.withAlpha(60),
              ),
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
                        tokenOf(s),
                        style: textTheme.labelLarge?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: color,
                        ),
                      ),
                      if (s.description.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          s.description,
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
        ),
      const SizedBox(height: 8),
    ];
  }

  void _insertSlashCommand(String cmd) {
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
