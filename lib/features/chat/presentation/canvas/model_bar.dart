part of '../chat_canvas_view.dart';

/// Vòng quota: nền là cả vòng, phần màu là tỉ lệ còn lại (bắt đầu từ đỉnh).
/// Vẽ tĩnh, không có animation lặp nên không cần ticker.
class _QuotaRingPainter extends CustomPainter {
  _QuotaRingPainter({
    required this.fraction,
    required this.color,
    required this.trackColor,
    this.stroke = 2.5,
  });

  final double fraction;
  final Color color;
  final Color trackColor;

  final double stroke;

  @override
  void paint(Canvas canvas, Size size) {
    final inset = stroke / 2;
    final rect = Rect.fromLTWH(
      inset,
      inset,
      size.width - stroke,
      size.height - stroke,
    );
    canvas.drawArc(
      rect,
      0,
      2 * math.pi,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..color = trackColor,
    );
    if (fraction <= 0) return;
    canvas.drawArc(
      rect,
      -math.pi / 2,
      2 * math.pi * fraction,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke
        ..strokeCap = StrokeCap.round
        ..color = color,
    );
  }

  @override
  bool shouldRepaint(_QuotaRingPainter old) =>
      old.fraction != fraction ||
      old.color != color ||
      old.trackColor != trackColor ||
      old.stroke != stroke;
}

extension _CanvasExtModelBar on _ChatCanvasViewState {
  /// Model thuộc Claude Code CLI (id dạng `claude-cli:<alias>`).
  /// Model máy phụ (`peer:` + id) được xét theo id gốc trên máy đó.
  bool _isClaudeCliModel(String modelId) =>
      remoteModelId(modelId).startsWith('claude-cli:');

  /// Model thuộc Claude Code CLI (`claude-cli:`), OpenAI Codex (`codex:`), hoặc Antigravity (`agy:`).
  /// Model máy phụ (`peer:` + id) được xét theo id gốc trên máy đó.
  String _providerKeyOfModel(String modelId) {
    final raw = remoteModelId(modelId);
    if (raw.startsWith('claude-cli:')) return 'claude';
    if (raw.startsWith('codex:')) return 'codex';
    return 'agy';
  }

  String _formatModelLabel(String modelId) => formatModelDisplay(
    modelId,
    labels: widget.modelLabels,
    effortLevels: resolveEffortLevels(widget.effortLevels),
    includeEffort: false,
  );

  /// Nhóm model đang chọn (theo id đầy đủ), null nếu không nằm trong danh sách đã lọc
  ModelGroup? _groupOfSelected(List<ModelGroup> groups) {
    for (final g in groups) {
      if (g.options.any((o) => o.id == widget.selectedModel)) return g;
    }
    return null;
  }

  /// Một nhóm model cho mỗi tài khoản agy sandbox đang đăng nhập. Id nhóm có tiền tố `<tài khoản>|` để không lẫn
  /// với nhóm của tài khoản chính; id model (`agy:<model>`) giữ nguyên để gửi lên server.
  List<_CliModelBucket> _buildSandboxBuckets() {
    final out = <_CliModelBucket>[];
    for (final set in widget.agySandboxModels) {
      if (set.modelIds.isEmpty) continue;
      final groups =
          sortModelGroupsForSelection(
                groupModels(
                  set.modelIds,
                  widget.modelLabels,
                  effortLevels: resolveEffortLevels(widget.effortLevels),
                ),
              )
              .map(
                (g) => ModelGroup(
                  id: '${set.accountId}|${g.id}',
                  label: g.label,
                  options: g.options,
                ),
              )
              .toList();
      if (groups.isEmpty) continue;
      out.add(
        _CliModelBucket(
          id: 'local:agy@${set.accountId}',
          label: 'Agy · ${set.label}',
          isPeer: false,
          provider: 'agy',
          groups: groups,
          accountId: set.accountId,
        ),
      );
    }
    return out;
  }

  /// Chèn nhóm sandbox ngay sau CLI `Agy` của tài khoản chính (hoặc cuối nếu không có)
  List<_CliModelBucket> _insertSandboxBuckets(
    List<_CliModelBucket> main,
    List<_CliModelBucket> sandbox,
  ) {
    if (sandbox.isEmpty) return main;
    final at = main.indexWhere((b) => b.id == 'local:agy');
    final out = [...main];
    out.insertAll(at < 0 ? out.length : at + 1, sandbox);
    return out;
  }

  /// Nhóm đang chọn trong các nhóm của tài khoản sandbox [accountId]
  ModelGroup? _sandboxGroupOfSelected(
    List<_CliModelBucket> sandbox,
    String accountId,
  ) {
    for (final b in sandbox) {
      if (b.accountId != accountId) continue;
      for (final g in b.groups) {
        if (g.options.any((o) => o.id == widget.selectedModel)) return g;
      }
    }
    return null;
  }

  /// Nhóm model ứng với giá trị popup [groupId], kèm tài khoản sandbox của nhóm (null = tài khoản chính)
  ({ModelGroup group, String? accountId})? _pickMenuGroup(
    List<_CliModelBucket> buckets,
    String groupId,
  ) {
    for (final b in buckets) {
      for (final g in b.groups) {
        if (g.id == groupId) return (group: g, accountId: b.accountId);
      }
    }
    return null;
  }

  /// Nhóm theo 6 CLI theo thứ tự: `Claude`, `Agy`, `Codex`, và các bản máy phụ tương ứng.
  /// Chỉ giữ các CLI có ít nhất một model.
  List<_CliModelBucket> _buildCliBuckets(List<ModelGroup> groups) {
    final host = widget.peerHost.trim();
    final peerHost = host.isEmpty ? 'máy phụ' : host;
    final defs = [
      (id: 'local:claude', label: 'Claude', isPeer: false, provider: 'claude'),
      (id: 'local:agy', label: 'Agy', isPeer: false, provider: 'agy'),
      (id: 'local:codex', label: 'Codex', isPeer: false, provider: 'codex'),
      (
        id: 'peer:claude',
        label: 'Claude - $peerHost',
        isPeer: true,
        provider: 'claude',
      ),
      (id: 'peer:agy', label: 'Agy - $peerHost', isPeer: true, provider: 'agy'),
      (
        id: 'peer:codex',
        label: 'Codex - $peerHost',
        isPeer: true,
        provider: 'codex',
      ),
    ];
    final buckets = <_CliModelBucket>[];
    for (final d in defs) {
      final matched = [
        for (final g in groups)
          if (isPeerModel(g.id) == d.isPeer &&
              _providerKeyOfModel(g.id) == d.provider)
            g,
      ];
      if (matched.isNotEmpty) {
        buckets.add(
          _CliModelBucket(
            id: d.id,
            label: d.label,
            isPeer: d.isPeer,
            provider: d.provider,
            groups: matched,
          ),
        );
      }
    }
    return buckets;
  }

  /// Bộ chọn model 2 bậc:
  /// - Bậc 1: chọn CLI (`Claude`, `Agy`, `Codex`, và bản máy phụ).
  /// - Bậc 2: chọn model thuộc CLI vừa chọn (kèm nút quay lại bậc 1).
  /// Chuyển nhóm giữ nguyên mức đang chọn nếu nhóm mới có, không thì dùng Medium.
  Widget _buildModelSelector(
    ColorScheme colorScheme,
    TextTheme textTheme,
    bool isMobile, {
    bool compactEffort = false,
  }) {
    final rawGroups = groupModels(
      _getFilteredModelsForSession(),
      widget.modelLabels,
      effortLevels: resolveEffortLevels(widget.effortLevels),
    );
    // Gom theo khối và ưu tiên các model Gemini lên đầu trong khối Antigravity (agy)
    final groups = sortModelGroupsForSelection(rawGroups);
    final sandboxBuckets = _buildSandboxBuckets();
    final buckets = _insertSandboxBuckets(
      _buildCliBuckets(groups),
      sandboxBuckets,
    );
    final accountSel = (widget.agyAccountId ?? '').trim().isEmpty
        ? null
        : widget.agyAccountId!.trim();
    final current = accountSel == null
        ? _groupOfSelected(groups)
        : _sandboxGroupOfSelected(sandboxBuckets, accountSel);
    final currentCliId = accountSel != null && sandboxBuckets.isNotEmpty
        ? 'local:agy@$accountSel'
        : () {
            final id = current?.id ?? widget.selectedModel;
            final peer = isPeerModel(id);
            final provider = _providerKeyOfModel(id);
            return '${peer ? 'peer' : 'local'}:$provider';
          }();
    final currentCli = buckets.where((b) => b.id == currentCliId).firstOrNull;
    final effort =
        (current?.options
                    .where((o) => o.id == widget.selectedModel)
                    .firstOrNull ??
                groups
                    .expand((g) => g.options)
                    .where((o) => o.id == widget.selectedModel)
                    .firstOrNull)
            ?.effort;
    final groupLabel =
        current?.label ?? _formatModelLabel(widget.selectedModel);

    final locked = _isComposerLocked;
    final name = ConstrainedBox(
      constraints: BoxConstraints(maxWidth: isMobile ? 112 : 200),
      child: Text(
        groupLabel,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: textTheme.labelSmall?.copyWith(
          fontSize: isMobile ? 11 : null,
          fontWeight: isMobile ? FontWeight.w700 : FontWeight.w800,
          color: isPeerModel(widget.selectedModel)
              ? colorScheme.tertiary
              : colorScheme.onSurface,
        ),
      ),
    );
    final modelPicker = PopupMenuButton<String>(
      key: const Key('model-selector-button'),
      enabled: !locked,
      tooltip: currentCli == null
          ? 'Chọn model: Claude Code CLI, Antigravity (agy) hoặc Codex'
          : 'Chọn model (${currentCli.label} · $groupLabel)',
      constraints: const BoxConstraints(minWidth: 220, maxWidth: 320),
      onOpened: () {
        _openedMenuToken = _conversationActionToken;
        // Thẻ chọn CLI tải quota mới mỗi lần mở: thanh quota đầu chat của tài khoản sandbox cũng phải tải lại,
        // nếu không hai nơi hiện hai số khác nhau
        if (_activeSandboxQuotaAccountId != null) {
          unawaited(_refreshSandboxQuotaIfNeeded(force: true));
        }
      },
      onSelected: (groupId) {
        if (_isComposerLocked || _openedMenuToken != _conversationActionToken) {
          return;
        }
        final picked = _pickMenuGroup(buckets, groupId);
        if (picked == null) return;
        widget.onSelectModel(
          picked.group.preferredOption(currentEffort: effort).id,
        );
        // Nhóm của tài khoản sandbox đặt tài khoản cho chat mới; nhóm tài khoản chính trả về null
        if (picked.accountId != accountSel) {
          widget.onAgyAccountChanged?.call(picked.accountId);
        }
      },
      itemBuilder: (ctx) => [
        _TwoStepModelMenuEntry(
          buckets: buckets,
          quotaReports: widget.quotaReports,
          serverBaseUrl: widget.serverBaseUrl,
          selectedGroupId: current?.id,
          currentCliId: currentCli?.id,
          // Dashboard không truyền repository: dùng repository mặc định như thanh quota đầu chat,
          // nếu không thẻ Agy · <tên> không có nguồn quota và hiện `—`
          sandboxRepository: _sandboxRepo,
        ),
      ],
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Mobile: bỏ icon để cụm model nhỏ gọn, nhường chỗ cho quota
          if (!isMobile) ...[
            Icon(
              Icons.memory_rounded,
              size: 13.5,
              color: isPeerModel(widget.selectedModel)
                  ? colorScheme.tertiary
                  : colorScheme.primary,
            ),
            const SizedBox(width: 5),
          ],
          if (isMobile) Flexible(child: name) else name,
          Icon(
            Icons.arrow_drop_down_rounded,
            size: 15,
            color: colorScheme.onSurfaceVariant,
          ),
        ],
      ),
    );

    return Opacity(
      opacity: locked ? 0.55 : 1.0,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (isMobile) Flexible(child: modelPicker) else modelPicker,
          if (current != null && current.hasEffortChoices) ...[
            const SizedBox(width: 4),
            PopupMenuButton<String>(
              key: const Key('model-effort-selector-button'),
              enabled: !locked,
              tooltip:
                  'Mức suy luận ${ModelGroup.effortLabel(effort ?? kDefaultModelEffort)}',
              onOpened: () => _openedMenuToken = _conversationActionToken,
              onSelected: (modelId) {
                if (_isComposerLocked ||
                    _openedMenuToken != _conversationActionToken) {
                  return;
                }
                widget.onSelectModel(modelId);
              },
              itemBuilder: (ctx) => [
                for (final option in current.options)
                  PopupMenuItem<String>(
                    value: option.id,
                    child: Text(
                      ModelGroup.effortLabel(option.effort ?? ''),
                      style: TextStyle(
                        fontWeight: option.id == widget.selectedModel
                            ? FontWeight.w800
                            : FontWeight.w500,
                      ),
                    ),
                  ),
              ],
              child: Container(
                padding: EdgeInsets.symmetric(
                  horizontal: isMobile ? 5 : 7,
                  vertical: isMobile ? 1 : 2,
                ),
                decoration: BoxDecoration(
                  color: colorScheme.primary.withAlpha(24),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: compactEffort
                    ? Icon(
                        Icons.tune_rounded,
                        size: 14,
                        color: colorScheme.primary,
                      )
                    : Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            ModelGroup.effortLabel(
                              effort ?? kDefaultModelEffort,
                            ),
                            style: textTheme.labelSmall?.copyWith(
                              fontSize: isMobile ? 10.5 : null,
                              fontWeight: FontWeight.w800,
                              color: colorScheme.primary,
                            ),
                          ),
                          Icon(
                            Icons.arrow_drop_down_rounded,
                            size: 15,
                            color: colorScheme.primary,
                          ),
                        ],
                      ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// Lọc model theo conversation: conversation trên máy chính giữ model cùng provider và cho
  /// phép chọn thêm model máy phụ (`peer:`) để tiếp tục thực thi qua cầu nối; conversation
  /// chạy trực tiếp trên máy phụ giữ model máy phụ cùng provider.
  List<String> _getFilteredModelsForSession() {
    final session = widget.session;
    if (session == null || widget.isNewConversationMode) {
      return widget.availableModels;
    }
    return modelsForConversation(
      availableModels: widget.availableModels,
      isNewConversation: false,
      isPeerSession: widget.isPeerSession,
      sessionSource: session.source,
    );
  }

  /// Tài khoản agy sandbox đang dùng cho thanh quota đầu chat (chỉ khi model là `agy:*` cục bộ).
  /// `null` nghĩa là dùng quota theo provider thông thường (Main / Claude / Codex / máy phụ).
  String? get _activeSandboxQuotaAccountId {
    final raw = (widget.agyAccountId ?? '').trim();
    if (raw.isEmpty || raw == 'main') return null;
    final model =
        widget.selectedModel.isNotEmpty && widget.selectedModel != 'default'
        ? widget.selectedModel
        : widget.quotaModel;
    if (isPeerModel(model)) return null;
    if (!isAgyChatModel(model)) return null;
    return raw;
  }

  AgySandboxRepository get _sandboxRepo =>
      widget.agySandboxRepository ??
      (_defaultSandboxRepo ??= AgySandboxRepositoryImpl(
        AppDependencies.socket,
      ));

  /// Báo cáo quota cho thanh đầu chat. Khi đang chọn tài khoản sandbox tuyệt đối không rơi về số của Main.
  QuotaReport? get _activeQuotaReport {
    final sbId = _activeSandboxQuotaAccountId;
    if (sbId != null) {
      return _sandboxQuotaAccountId == sbId
          ? _sandboxQuotaReport
          : QuotaReport.loading(kQuotaProviderAgy);
    }
    return widget.quotaReports[_quotaProvider];
  }

  /// Tải quota một lần cho tài khoản sandbox đang chọn (không polling bằng Timer).
  Future<void> _refreshSandboxQuotaIfNeeded({
    bool force = false,
    bool allowSetState = true,
  }) async {
    final sbId = _activeSandboxQuotaAccountId;
    if (sbId == null) {
      if (_sandboxQuotaAccountId != null || _sandboxQuotaReport != null) {
        _sandboxQuotaSeq++;
        void clear() {
          _sandboxQuotaAccountId = null;
          _sandboxQuotaReport = null;
        }

        if (allowSetState) {
          _applyState(clear);
        } else {
          clear();
        }
      }
      return;
    }
    if (!force && _sandboxQuotaAccountId == sbId) return;

    final seq = ++_sandboxQuotaSeq;
    final server = widget.serverBaseUrl.trim();
    if (server.isEmpty) {
      void missing() {
        _sandboxQuotaAccountId = sbId;
        _sandboxQuotaReport = QuotaReport.missing(
          kQuotaProviderAgy,
          'Chưa kết nối máy chủ để đọc quota tài khoản sandbox',
        );
      }

      if (allowSetState) {
        _applyState(missing);
      } else {
        missing();
      }
      return;
    }

    void begin() {
      // Làm mới lại cùng tài khoản thì giữ số đang hiện cho tới khi có số mới (không nháy "đang tải")
      final keep =
          _sandboxQuotaAccountId == sbId && _sandboxQuotaReport != null;
      _sandboxQuotaAccountId = sbId;
      if (!keep) _sandboxQuotaReport = QuotaReport.loading(kQuotaProviderAgy);
    }

    if (allowSetState) {
      _applyState(begin);
    } else {
      begin();
    }

    QuotaReport? fetched;
    try {
      fetched = await _sandboxRepo.fetchQuota(server, sbId);
    } catch (_) {
      fetched = QuotaReport.missing(
        kQuotaProviderAgy,
        'Không đọc được quota tài khoản sandbox',
      );
    }
    if (!mounted || seq != _sandboxQuotaSeq) return;

    final next = fetched == null
        ? QuotaReport.missing(
            kQuotaProviderAgy,
            'Không lấy được dữ liệu quota tài khoản sandbox',
          )
        : (!fetched.hasData && fetched.error.trim().isEmpty
              ? QuotaReport.missing(
                  kQuotaProviderAgy,
                  'Tài khoản sandbox chưa có dữ liệu quota',
                )
              : fetched);
    _applyState(() => _sandboxQuotaReport = next);
  }

  /// Provider của thanh quota, luôn lấy theo model đang chọn ở chatbox
  /// (`peer:<provider>` nếu model thuộc máy bridge). Fallback về `quotaScope` nếu chưa chọn model.
  String get _quotaProvider {
    if (widget.selectedModel.isNotEmpty && widget.selectedModel != 'default') {
      return quotaScopeFromModel(widget.selectedModel);
    }
    if (widget.quotaScope.isNotEmpty) return widget.quotaScope;
    return kQuotaProviderAgy;
  }

  /// Thanh chat và menu CLI dùng cùng quy tắc chọn nhóm quota của Agy.
  /// Thiếu dữ liệu thì [primaryGroup] là null và [error] ghi lý do.
  static ({
    ModelQuotaGroup? primaryGroup,
    ModelQuotaBucket? fiveHourBucket,
    String error,
  })
  _resolveQuota(QuotaReport? report, String provider, String model) {
    final error = report == null
        ? 'Chưa lấy được dữ liệu quota'
        : (report.error.isEmpty ? 'Không có dữ liệu quota' : report.error);
    final groups = (report?.groups ?? const <ModelQuotaGroup>[])
        .where((g) => g.buckets.isNotEmpty)
        .toList();
    final baseQuotaProvider = quotaProviderOf(provider);
    if (baseQuotaProvider == kQuotaProviderClaude ||
        baseQuotaProvider == kQuotaProviderCodex) {
      return (
        primaryGroup: groups.firstOrNull,
        fiveHourBucket: groups.firstOrNull?.fiveHourBucket,
        error: error,
      );
    }

    ModelQuotaGroup? gemini;
    ModelQuotaGroup? claudeGpt;
    ModelQuotaGroup? argon;
    for (final g in groups) {
      final lower = g.displayName.toLowerCase();
      if (lower.contains('argon')) {
        argon = g;
      } else if (lower.contains('claude') || lower.contains('gpt')) {
        claudeGpt = g;
      } else if (lower.contains('gemini')) {
        gemini = g;
      }
    }

    final m = model.toLowerCase();
    final ModelQuotaGroup? primary;
    if (m.contains('claude') || m.contains('gpt')) {
      primary = claudeGpt ?? gemini;
    } else if (m.contains('argon')) {
      primary = argon ?? gemini;
    } else {
      primary = gemini ?? argon ?? claudeGpt ?? groups.firstOrNull;
    }
    return (
      primaryGroup: primary,
      fiveHourBucket: primary?.fiveHourBucket ?? gemini?.fiveHourBucket,
      error: error,
    );
  }

  Color _quotaStatusColor(double remainingPct) =>
      quotaStatusColor(context, remainingPct);

  /// Chip context: số token đang dùng / giới hạn của model, kèm thanh tiến trình.
  /// Ẩn khi chưa có dữ liệu (session mới hoặc model không rõ giới hạn).
  Widget _buildContextChip(
    ColorScheme colorScheme,
    TextTheme textTheme, {
    bool compact = false,
  }) {
    final session = widget.session;
    final tokens = session?.contextTokens ?? 0;
    final limit =
        widget.modelContextLimits[widget.selectedModel] ??
        widget.modelContextLimits[session?.contextModel ?? ''] ??
        0;
    if (tokens <= 0 || limit <= 0) return const SizedBox.shrink();

    final ratio = (tokens / limit).clamp(0.0, 1.0).toDouble();
    final pct = ratio * 100;
    final color = pct >= 90
        ? colorScheme.error
        : pct >= 70
        ? context.status.warning
        : colorScheme.onSurfaceVariant;

    final tooltip =
        'Context đang dùng: $tokens / $limit token (${pct.toStringAsFixed(0)}%)';

    // Mobile: chỉ hiện phần trăm để nhường chỗ cho thanh quota
    if (compact) {
      return Padding(
        padding: const EdgeInsets.only(right: 6),
        child: Tooltip(
          message: tooltip,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: colorScheme.outlineVariant.withAlpha(160),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.data_usage, size: 12, color: color),
                const SizedBox(width: 3),
                Text(
                  '${pct.round()}%',
                  style: textTheme.labelSmall?.copyWith(
                    color: color,
                    fontWeight: FontWeight.w700,
                    fontSize: 10.5,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Tooltip(
        message: tooltip,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: colorScheme.outlineVariant.withAlpha(160),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.data_usage, size: 14, color: color),
              const SizedBox(width: 4),
              Text(
                '${_ChatCanvasViewState._formatTokensShort(tokens)} / ${_ChatCanvasViewState._formatTokensShort(limit)}',
                style: textTheme.labelSmall?.copyWith(
                  color: color,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(width: 6),
              SizedBox(
                width: 28,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(3),
                  child: LinearProgressIndicator(
                    value: ratio,
                    minHeight: 4,
                    color: color,
                    backgroundColor: colorScheme.surfaceContainerHighest,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// [2] THANH THÔNG TIN GỌN TRÊN ĐỈNH ĐẢO CHAT: Model, Effort, Context % và Quota ngắn gọn
  /// Nút mở cấu hình tự gửi lại khi chạm giới hạn của conversation đang mở.
  /// Có lịch đang chờ thì đổi icon sang đồng hồ cát màu cảnh báo.
  Widget _buildRetryConfigButton(BuildContext context) {
    final conversationId = widget.session?.id;
    final fetch = widget.onFetchRetryConfig;
    final save = widget.onSaveRetryConfig;
    final enabled =
        conversationId != null &&
        fetch != null &&
        save != null &&
        !widget.isPeerSession &&
        !_isSyncLocked &&
        (widget.blockedReason?.trim().isEmpty ?? true);
    final hasPending =
        widget.pendingRetry != null &&
        widget.pendingRetry!.conversationId == conversationId;
    final color = hasPending
        ? context.status.warning
        : context.scheme.onSurfaceVariant;

    return Tooltip(
      message: enabled
          ? 'Tự gửi lại khi chạm giới hạn'
          : 'Mở một conversation để cấu hình tự gửi lại',
      child: IconButton(
        visualDensity: VisualDensity.compact,
        constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
        padding: EdgeInsets.zero,
        iconSize: 16,
        onPressed: enabled
            ? () => _openRetryConfig(context, conversationId, fetch, save)
            : null,
        icon: hasPending
            ? SpinningIcon(
                icon: Icons.hourglass_top_rounded,
                size: 16,
                color: color,
              )
            : Icon(Icons.autorenew_rounded, color: color),
      ),
    );
  }

  Future<void> _openRetryConfig(
    BuildContext context,
    String conversationId,
    Future<ConversationRetryConfig?> Function(String conversationId) fetch,
    Future<({bool ok, String message})> Function(ConversationRetryConfig config)
    save,
  ) async {
    if (_isSyncLocked) return;
    final actionToken = _conversationActionToken;
    final loaded = await fetch(conversationId);
    if (!context.mounted ||
        !mounted ||
        actionToken != _conversationActionToken ||
        _isSyncLocked) {
      return;
    }
    final pending = widget.pendingRetry?.conversationId == conversationId
        ? widget.pendingRetry
        : null;
    await showRetryConfigSheet(
      context: context,
      initial:
          loaded ?? ConversationRetryConfig(conversationId: conversationId),
      onSave: (config) async {
        final lock = _syncInteractionLock();
        if (!mounted ||
            actionToken != _conversationActionToken ||
            lock != null) {
          return (
            ok: false,
            message: lock?.reason ?? 'Hội thoại đã thay đổi, vui lòng thử lại.',
          );
        }
        return save(config);
      },
      pending: pending,
      onCancelPending: widget.onCancelRetry == null
          ? null
          : () async {
              if (!mounted ||
                  actionToken != _conversationActionToken ||
                  _isSyncLocked) {
                return;
              }
              await widget.onCancelRetry!();
            },
      onSendPending: widget.onSendRetryNow == null
          ? null
          : () async {
              final lock = _syncInteractionLock();
              if (!mounted ||
                  actionToken != _conversationActionToken ||
                  lock != null) {
                return (
                  ok: false,
                  message:
                      lock?.reason ??
                      'Hội thoại đã thay đổi, vui lòng thử lại.',
                );
              }
              return widget.onSendRetryNow!();
            },
    );
  }

  Widget _buildModelUsageMiddleBar(BuildContext context, bool isMobile) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    final report = _activeQuotaReport;
    final resolved = _resolveQuota(
      report,
      _quotaProvider,
      widget.selectedModel.isNotEmpty && widget.selectedModel != 'default'
          ? widget.selectedModel
          : widget.quotaModel,
    );
    final quotaLoading = report?.loading ?? false;
    final needsVerification = report?.needsVerification ?? false;
    final primaryGroup = resolved.primaryGroup;

    final weeklyBucket = primaryGroup?.weeklyBucket;
    final fiveHourBucket = resolved.fiveHourBucket;

    Widget quota({bool showReset = true}) => InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => _showQuotaSheet(context),
      child: primaryGroup == null
          ? needsVerification
                ? Tooltip(
                    message: resolved.error,
                    child: Container(
                      key: const Key('quota-verification-chip'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: context.status.warning.withAlpha(32),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: context.status.warning.withAlpha(150),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.verified_user_outlined,
                            size: 12,
                            color: context.status.warning,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            'Cần xác minh',
                            style: textTheme.labelSmall?.copyWith(
                              fontSize: 10.5,
                              color: context.status.warning,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                : Tooltip(
                    message: resolved.error,
                    child: Text(
                      quotaLoading ? 'Quota…' : 'Quota —',
                      style: textTheme.labelSmall?.copyWith(
                        fontSize: 10.5,
                        color: colorScheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  )
          : _buildCompactQuotaStrip(
              colorScheme,
              textTheme,
              weeklyBucket: weeklyBucket,
              fiveHourBucket: fiveHourBucket,
              isMobile: isMobile,
              showReset: showReset,
            ),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final scaledWidth =
            constraints.maxWidth /
            (MediaQuery.textScalerOf(context).scale(10) / 10);
        if (isMobile && scaledWidth >= 265) {
          final contextChip = _buildContextChip(
            colorScheme,
            textTheme,
            compact: true,
          );
          final hasContext = contextChip is! SizedBox;
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
            child: Row(
              children: [
                Flexible(
                  child: _buildModelSelector(
                    colorScheme,
                    textTheme,
                    true,
                    compactEffort: hasContext && scaledWidth < 320,
                  ),
                ),
                const SizedBox(width: 4),
                contextChip,
                _buildRetryConfigButton(context),
                const SizedBox(width: 3),
                quota(showReset: scaledWidth >= (hasContext ? 360 : 320)),
              ],
            ),
          );
        }
        final compactBar = isMobile || constraints.maxWidth < 540;
        if (compactBar) {
          // Màn hẹp / khung chat chia đôi: Wrap tự xuống dòng gọn, không bị tràn mép phải.
          return Padding(
            padding: EdgeInsets.symmetric(
              horizontal: isMobile ? 2 : 4,
              vertical: isMobile ? 1 : 2,
            ),
            child: Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: isMobile ? 4 : 6,
              runSpacing: isMobile ? 2 : 4,
              children: [
                _buildModelSelector(colorScheme, textTheme, isMobile),
                _buildContextChip(colorScheme, textTheme, compact: true),
                _buildRetryConfigButton(context),
                quota(showReset: !isMobile),
              ],
            ),
          );
        }

        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          child: Row(
            children: [
              _buildModelSelector(colorScheme, textTheme, isMobile),
              const SizedBox(width: 6),
              _buildContextChip(colorScheme, textTheme, compact: isMobile),
              const SizedBox(width: 2),
              _buildRetryConfigButton(context),
              const Spacer(),
              quota(),
            ],
          ),
        );
      },
    );
  }

  Widget _buildCompactQuotaStrip(
    ColorScheme colorScheme,
    TextTheme textTheme, {
    required ModelQuotaBucket? weeklyBucket,
    required ModelQuotaBucket? fiveHourBucket,
    required bool isMobile,
    required bool showReset,
  }) {
    Widget badge(String label, ModelQuotaBucket? bucket) {
      final pct = bucket?.remainingPercent;
      final color = pct == null
          ? colorScheme.onSurfaceVariant
          : _quotaStatusColor(pct);
      final reset = bucket == null || !showReset
          ? null
          : formatQuotaResetCompact(bucket.resetTime);
      final resetDetail = bucket == null
          ? null
          : formatQuotaReset(bucket.resetTime);
      final description = pct == null
          ? '$label chưa có quota'
          : '$label còn ${pct.round()}%';
      final tooltip = resetDetail == null
          ? description
          : '$description · $resetDetail';
      final dot = Container(
        width: 6,
        height: 6,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      );
      if (isMobile) {
        // Mobile: vòng tròn theo % còn lại, số % ở giữa; nhãn và giờ reset nằm bên phải
        final fraction = bucket == null
            ? 0.0
            : bucket.remainingFraction.clamp(0.0, 1.0).toDouble();
        return Tooltip(
          message: tooltip,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              RepaintBoundary(
                child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CustomPaint(
                    painter: _QuotaRingPainter(
                      fraction: fraction,
                      stroke: 2,
                      color: color,
                      trackColor: colorScheme.outlineVariant.withAlpha(160),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(2.5),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          pct == null ? '—' : '${pct.round()}%',
                          maxLines: 1,
                          style: textTheme.labelSmall?.copyWith(
                            fontFamily: 'monospace',
                            fontSize: 7.5,
                            height: 1,
                            fontWeight: FontWeight.w800,
                            color: colorScheme.onSurface,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 3),
              Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    maxLines: 1,
                    style: textTheme.labelSmall?.copyWith(
                      fontSize: 9,
                      height: 1.08,
                      fontWeight: FontWeight.w700,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                  if (reset != null)
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 60),
                      child: Text(
                        '↻ $reset',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.labelSmall?.copyWith(
                          fontSize: 8,
                          height: 1.05,
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        );
      }
      return Tooltip(
        message: tooltip,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            dot,
            const SizedBox(width: 4),
            Text(
              '$label ${pct == null ? '—' : '${pct.round()}%'}${reset != null ? ' ($reset)' : ''}',
              style: textTheme.labelSmall?.copyWith(
                fontFamily: 'monospace',
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                color: color,
              ),
            ),
          ],
        ),
      );
    }

    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: isMobile ? 0 : 4,
        vertical: isMobile ? 1 : 2,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          badge('Tuần', weeklyBucket),
          if (isMobile)
            const SizedBox(width: 5)
          else
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 5),
              child: Text(
                '•',
                style: TextStyle(
                  fontSize: 10,
                  color: colorScheme.onSurfaceVariant.withAlpha(140),
                ),
              ),
            ),
          badge('5h', fiveHourBucket),
        ],
      ),
    );
  }

  /// Bảng chi tiết quota theo model đang chọn ở chatbox (máy chính hoặc máy bridge).
  /// Provider chưa có dữ liệu vẫn hiện mục với lý do.
  void _showQuotaSheet(BuildContext context) {
    final sbId = _activeSandboxQuotaAccountId;
    if (sbId != null) {
      showQuotaDetailSheet(context, [
        _activeQuotaReport ??
            QuotaReport.missing(
              kQuotaProviderAgy,
              'Chưa lấy được dữ liệu quota tài khoản sandbox',
            ),
      ], onRecheckAgyVerification: widget.onRecheckAgyVerification);
      return;
    }
    final providers = _quotaProvider.isEmpty
        ? const [kQuotaProviderAgy, kQuotaProviderClaude, kQuotaProviderCodex]
        : [_quotaProvider];
    showQuotaDetailSheet(context, [
      for (final p in providers)
        widget.quotaReports[p] ?? QuotaReport.missing(p),
    ], onRecheckAgyVerification: widget.onRecheckAgyVerification);
  }
}

class _CliModelBucket {
  const _CliModelBucket({
    required this.id,
    required this.label,
    required this.isPeer,
    required this.provider,
    required this.groups,
    this.accountId,
  });

  final String id;
  final String label;
  final bool isPeer;
  final String provider;
  final List<ModelGroup> groups;

  /// Tài khoản agy sandbox của nhóm này; null với tài khoản chính và máy phụ
  final String? accountId;

  String get quotaScope {
    if (accountId != null) return '$provider@$accountId';
    return isPeer ? '$kPeerQuotaScopePrefix$provider' : provider;
  }

  IconData get icon {
    if (isPeer) return Icons.lan_rounded;
    return switch (provider) {
      'claude' => Icons.terminal_rounded,
      'codex' => Icons.code_rounded,
      _ => Icons.hub_rounded,
    };
  }
}

/// Nội dung popup chọn model 2 bậc bên trong `PopupMenuButton`:
/// - Bậc 1: danh sách CLI (`Claude`, `Agy`, `Codex`, và bản máy phụ).
/// - Bậc 2: danh sách model của CLI đã chọn (kèm nút quay lại bậc 1).
class _TwoStepModelMenuEntry extends PopupMenuEntry<String> {
  const _TwoStepModelMenuEntry({
    required this.buckets,
    required this.quotaReports,
    required this.serverBaseUrl,
    required this.selectedGroupId,
    required this.currentCliId,
    this.sandboxRepository,
  });

  final List<_CliModelBucket> buckets;
  final Map<String, QuotaReport> quotaReports;
  final String serverBaseUrl;
  final String? selectedGroupId;
  final String? currentCliId;

  /// Đọc quota của từng tài khoản sandbox (`GET /api/quota/agy?accountId=`)
  final AgySandboxRepository? sandboxRepository;

  @override
  double get height => kMinInteractiveDimension;

  @override
  bool represents(String? value) =>
      value != null && buckets.any((b) => b.groups.any((g) => g.id == value));

  @override
  State<_TwoStepModelMenuEntry> createState() => _TwoStepModelMenuEntryState();
}

class _TwoStepModelMenuEntryState extends State<_TwoStepModelMenuEntry> {
  String? _activeCliId;
  final _reports = <String, QuotaReport>{};

  @override
  void initState() {
    super.initState();
    // Chỉ có 1 CLI khả dụng (ví dụ conversation máy phụ): mở thẳng danh sách model
    if (widget.buckets.length == 1) {
      _activeCliId = widget.buckets.first.id;
      return;
    }
    _reports.addAll(widget.quotaReports);
    if (widget.serverBaseUrl.isEmpty) return;

    // Popup có route riêng. Chỉ tải một lần khi mở, không chờ máy phụ để hiện máy chính.
    Future<QuotaSnapshot?>? local;
    for (final bucket in widget.buckets) {
      final scope = bucket.quotaScope;
      _reports.putIfAbsent(scope, () => QuotaReport.loading(scope));
      final Future<QuotaReport?> request;
      if (bucket.isPeer) {
        request = AppDependencies.bridge.fetchPeerQuota(
          widget.serverBaseUrl,
          provider: bucket.provider,
        );
      } else if (bucket.accountId != null) {
        final repo = widget.sandboxRepository;
        request = repo == null
            ? Future.value(null)
            : repo.fetchQuota(widget.serverBaseUrl, bucket.accountId!);
      } else {
        local ??= AppDependencies.quota.fetchAll(widget.serverBaseUrl);
        request = local.then(
          (snapshot) => switch (scope) {
            kQuotaProviderClaude => snapshot?.claude,
            kQuotaProviderCodex => snapshot?.codex,
            _ => snapshot?.agy,
          },
        );
      }
      unawaited(_loadReport(scope, request));
    }
  }

  Future<void> _loadReport(String scope, Future<QuotaReport?> request) async {
    QuotaReport? report;
    try {
      report = await request.timeout(const Duration(seconds: 8));
    } catch (_) {
      report = QuotaReport.missing(scope);
    }
    if (!mounted) return;
    setState(() => _reports[scope] = report ?? QuotaReport.missing(scope));
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final menuWidth = math.min(268.0, MediaQuery.sizeOf(context).width - 48);
    final duration = reduceMotionOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 180);

    if (widget.buckets.isEmpty) {
      return SizedBox(
        width: menuWidth,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Text(
            'Chưa có model nào',
            style: textTheme.bodyMedium?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }

    final activeBucket = _activeCliId == null
        ? null
        : widget.buckets.where((b) => b.id == _activeCliId).firstOrNull;

    return SizedBox(
      width: menuWidth,
      child: AnimatedSize(
        duration: duration,
        curve: Curves.easeOutCubic,
        alignment: Alignment.topCenter,
        child: activeBucket == null
            ? _buildCliStep(colorScheme, textTheme)
            : _buildModelsStep(colorScheme, textTheme, activeBucket),
      ),
    );
  }

  Widget _buildCliStep(ColorScheme colorScheme, TextTheme textTheme) {
    final headerStyle = textTheme.labelSmall?.copyWith(
      fontSize: 11,
      height: 1.2,
      fontWeight: FontWeight.w700,
      color: colorScheme.onSurfaceVariant,
    );
    return Padding(
      key: const ValueKey('cli-step'),
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 5,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 5, 8, 3),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              spacing: 8,
              children: [
                Text('Chọn CLI', style: headerStyle),
                Text('Quota còn lại', style: headerStyle),
              ],
            ),
          ),
          for (final bucket in widget.buckets)
            _buildCliRow(colorScheme, textTheme, bucket),
        ],
      ),
    );
  }

  Widget _buildCliRow(
    ColorScheme colorScheme,
    TextTheme textTheme,
    _CliModelBucket bucket,
  ) {
    final isCurrent = bucket.id == widget.currentCliId;
    final accent = bucket.isPeer ? colorScheme.tertiary : colorScheme.primary;
    final report = _reports[bucket.quotaScope];
    final selected = isCurrent ? widget.selectedGroupId : null;
    final resolved = _CanvasExtModelBar._resolveQuota(
      report,
      bucket.provider,
      selected ?? bucket.groups.first.id,
    );
    return Material(
      key: Key('cli-option-${bucket.id}'),
      type: MaterialType.transparency,
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () => setState(() => _activeCliId = bucket.id),
        child: Container(
          constraints: const BoxConstraints(minHeight: 36),
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 2),
          child: Row(
            children: [
              Icon(bucket.icon, size: 16, color: accent),
              const SizedBox(width: 8),
              Expanded(
                flex: 2,
                child: Row(
                  children: [
                    Flexible(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            bucket.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.bodyMedium?.copyWith(
                              fontSize: 13,
                              fontWeight: isCurrent
                                  ? FontWeight.w800
                                  : FontWeight.w600,
                              color: colorScheme.onSurface,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (isCurrent) ...[
                      const SizedBox(width: 4),
                      Icon(Icons.check_rounded, size: 14, color: accent),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 6),
              Expanded(
                flex: 3,
                child: Row(
                  spacing: 4,
                  children: [
                    Expanded(
                      child: _buildCliQuota(
                        'Tuần',
                        resolved.primaryGroup?.weeklyBucket,
                        loading: report?.loading == true,
                      ),
                    ),
                    Expanded(
                      child: _buildCliQuota(
                        '5h',
                        resolved.fiveHourBucket,
                        loading: report?.loading == true,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              Icon(
                Icons.chevron_right_rounded,
                size: 16,
                color: colorScheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCliQuota(
    String label,
    ModelQuotaBucket? bucket, {
    required bool loading,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final style = Theme.of(context).textTheme.labelSmall;
    final pct = bucket?.remainingPercent.clamp(0.0, 100.0);
    final tone = pct == null
        ? scheme.onSurfaceVariant
        : quotaStatusColor(context, pct);
    final period = label == '5h' ? '5 giờ' : 'tuần';
    final (value, description) = switch (pct) {
      final percent? => (
        '${percent.round()}%',
        'Quota $period còn ${percent.round()}%',
      ),
      null when loading => ('…', 'Đang tải quota $period'),
      _ => ('—', 'Chưa có quota $period'),
    };
    final resetTime = bucket?.resetTime ?? '';
    final reset = formatQuotaResetCompact(resetTime);
    final resetDetail = formatQuotaReset(resetTime);

    final accessibleLabel = resetDetail == null
        ? description
        : '$description · $resetDetail';

    return Tooltip(
      message: accessibleLabel,
      excludeFromSemantics: true,
      child: Semantics(
        label: accessibleLabel,
        excludeSemantics: true,
        child: Row(
          spacing: 3,
          children: [
            SizedBox.square(
              dimension: 24,
              child: CustomPaint(
                painter: _QuotaRingPainter(
                  fraction: (pct ?? 0) / 100,
                  color: tone,
                  trackColor: scheme.outlineVariant,
                ),
                child: Padding(
                  padding: const EdgeInsets.all(3),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      value,
                      style: style?.copyWith(
                        fontSize: 8,
                        height: 1,
                        fontWeight: FontWeight.w800,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: style?.copyWith(
                      fontSize: 9.5,
                      height: 1.1,
                      fontWeight: FontWeight.w700,
                      color: scheme.onSurface,
                    ),
                  ),
                  if (reset != null)
                    Text(
                      reset,
                      style: style?.copyWith(
                        fontSize: 8.5,
                        height: 1.1,
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildModelsStep(
    ColorScheme colorScheme,
    TextTheme textTheme,
    _CliModelBucket bucket,
  ) {
    final accent = bucket.isPeer ? colorScheme.tertiary : colorScheme.primary;
    final canGoBack = widget.buckets.length > 1;
    final headerContent = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      child: Row(
        children: [
          if (canGoBack) ...[
            Icon(Icons.arrow_back_rounded, size: 16, color: accent),
            const SizedBox(width: 8),
          ] else ...[
            Icon(bucket.icon, size: 15, color: accent),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: Text(
              bucket.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textTheme.labelMedium?.copyWith(
                fontWeight: FontWeight.w800,
                color: accent,
              ),
            ),
          ),
        ],
      ),
    );

    return Column(
      key: ValueKey('model-step-${bucket.id}'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (canGoBack)
          InkWell(
            key: const Key('model-menu-back'),
            onTap: () => setState(() => _activeCliId = null),
            child: headerContent,
          )
        else
          headerContent,
        const Divider(height: 1),
        for (final group in bucket.groups)
          _buildModelRow(colorScheme, textTheme, bucket, group),
      ],
    );
  }

  Widget _buildModelRow(
    ColorScheme colorScheme,
    TextTheme textTheme,
    _CliModelBucket bucket,
    ModelGroup group,
  ) {
    final isCurrent = group.id == widget.selectedGroupId;
    final accent = bucket.isPeer ? colorScheme.tertiary : colorScheme.primary;
    return InkWell(
      key: Key('model-option-${group.id}'),
      onTap: () => Navigator.of(context).pop(group.id),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          children: [
            Icon(
              Icons.auto_awesome_rounded,
              size: 15,
              color: bucket.isPeer
                  ? colorScheme.tertiary
                  : isCurrent
                  ? colorScheme.primary
                  : colorScheme.onSurfaceVariant,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                group.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.bodyMedium?.copyWith(
                  fontWeight: isCurrent ? FontWeight.w800 : FontWeight.w500,
                ),
              ),
            ),
            if (isCurrent) Icon(Icons.check_rounded, size: 15, color: accent),
          ],
        ),
      ),
    );
  }
}
