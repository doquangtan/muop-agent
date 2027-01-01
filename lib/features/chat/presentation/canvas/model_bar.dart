part of '../chat_canvas_view.dart';

/// Tra cứu giới hạn context (token tối đa) cho [selectedModel] hoặc [contextModel].
/// Tự bỏ hậu tố tài khoản sandbox sau `@`, biến thể opencode sau `#` và hậu tố mức suy luận cuối cùng sau `-`.
int resolveModelContextLimit(
  Map<String, int> limits,
  String selectedModel, [
  String? contextModel,
]) {
  if (limits.isEmpty) return 0;
  for (final raw in [selectedModel, contextModel ?? '']) {
    final clean = raw.split('@').first.trim();
    if (clean.isEmpty) continue;
    final direct = limits[clean];
    if (direct != null && direct > 0) return direct;
    if (isOpencodeModelId(clean)) {
      final parsed = parseOpencodeModelId(clean);
      if (parsed != null) {
        final baseLimit = limits[parsed.baseId];
        if (baseLimit != null && baseLimit > 0) return baseLimit;
      }
      continue;
    }
    final dash = clean.lastIndexOf('-');
    if (dash > 0) {
      final base = clean.substring(0, dash);
      final baseLimit = limits[base];
      if (baseLimit != null && baseLimit > 0) return baseLimit;
    }
  }
  return 0;
}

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
  bool _isClaudeCliModel(String modelId) => modelId.startsWith('claude-cli:');

  /// Model thuộc Claude Code CLI (`claude-cli:`), OpenAI Codex (`codex:`), opencode (`opencode:`), hoặc Antigravity (`agy:`).
  String _providerKeyOfModel(String modelId) {
    if (modelId.startsWith('claude-cli:')) return 'claude';
    if (modelId.startsWith('codex:')) return 'codex';
    if (isOpencodeModelId(modelId)) return kOpencodeProvider;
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

  /// Tài khoản sandbox đã đăng nhập của từng CLI: agy, Claude Code, Codex. `id` của CLI là khóa `local:<provider>`.
  List<
    ({
      String cliId,
      String label,
      String provider,
      List<AgySandboxModelSet> sets,
    })
  >
  get _sandboxSources => [
    (
      cliId: 'local:claude',
      label: 'Claude',
      provider: 'claude',
      sets: widget.claudeSandboxModels,
    ),
    (
      cliId: 'local:agy',
      label: 'Agy',
      provider: 'agy',
      sets: widget.agySandboxModels,
    ),
    (
      cliId: 'local:codex',
      label: 'Codex',
      provider: 'codex',
      sets: widget.codexSandboxModels,
    ),
  ];

  /// Một nhóm model cho mỗi tài khoản sandbox đang đăng nhập của từng CLI. Id nhóm có tiền tố `<tài khoản>|` để
  /// không lẫn với nhóm của tài khoản chính; id model (`agy:<model>`, `claude-cli:<model>`, `codex:<model>`) giữ
  /// nguyên, hậu tố `@<tài khoản>` chỉ được gắn lúc gửi.
  List<_CliModelBucket> _buildSandboxBuckets() {
    final out = <_CliModelBucket>[];
    for (final source in _sandboxSources) {
      for (final set in source.sets) {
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
            id: '${source.cliId}@${set.accountId}',
            label: '${source.label} · ${set.label}',
            provider: source.provider,
            groups: groups,
            accountId: set.accountId,
          ),
        );
      }
    }
    return out;
  }

  /// Chèn nhóm sandbox ngay sau CLI tương ứng của tài khoản chính (`Claude`, `Agy`, `Codex`);
  /// CLI không có nhóm chính thì nhóm sandbox nằm cuối.
  List<_CliModelBucket> _insertSandboxBuckets(
    List<_CliModelBucket> main,
    List<_CliModelBucket> sandbox,
  ) {
    if (sandbox.isEmpty) return main;
    final out = [...main];
    for (final source in _sandboxSources) {
      final mine = [
        for (final b in sandbox)
          if (b.provider == source.provider) b,
      ];
      if (mine.isEmpty) continue;
      final at = out.indexWhere((b) => b.id == source.cliId);
      out.insertAll(at < 0 ? out.length : at + 1, mine);
    }
    return out;
  }

  /// Nhóm đang chọn trong các nhóm của tài khoản sandbox [accountId] thuộc CLI [provider]
  ModelGroup? _sandboxGroupOfSelected(
    List<_CliModelBucket> sandbox,
    String accountId,
    String provider,
  ) {
    for (final b in sandbox) {
      if (b.accountId != accountId || b.provider != provider) continue;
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

  /// Nhóm theo 4 CLI theo thứ tự: `Claude`, `Agy`, `Codex`, `opencode`. Chỉ giữ các CLI có ít nhất một model.
  List<_CliModelBucket> _buildCliBuckets(List<ModelGroup> groups) {
    const defs = [
      (id: 'local:claude', label: 'Claude', provider: 'claude'),
      (id: 'local:agy', label: 'Agy', provider: 'agy'),
      (id: 'local:codex', label: 'Codex', provider: 'codex'),
      (id: 'local:opencode', label: 'opencode', provider: kOpencodeProvider),
    ];
    final buckets = <_CliModelBucket>[];
    for (final d in defs) {
      final matched = [
        for (final g in groups)
          if (_providerKeyOfModel(g.id) == d.provider) g,
      ];
      if (matched.isNotEmpty) {
        buckets.add(
          _CliModelBucket(
            id: d.id,
            label: d.label,
            provider: d.provider,
            groups: matched,
          ),
        );
      }
    }
    return buckets;
  }

  /// Bộ chọn model 2 bậc:
  /// - Bậc 1: chọn CLI (`Claude`, `Agy`, `Codex`).
  /// - Bậc 2: chọn model thuộc CLI vừa chọn (kèm nút quay lại bậc 1).
  /// Chuyển nhóm giữ nguyên mức đang chọn nếu nhóm mới có, không thì dùng Medium.
  Widget _buildModelSelector(
    ColorScheme colorScheme,
    TextTheme textTheme,
    bool isMobile, {
    bool narrow = false,
    bool compactEffort = false,
  }) {
    final compact = isMobile || narrow;
    final rawGroups = groupModels(
      widget.availableModels,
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
    final selectedProvider = _providerKeyOfModel(widget.selectedModel);
    final current = accountSel == null
        ? _groupOfSelected(groups)
        : _sandboxGroupOfSelected(sandboxBuckets, accountSel, selectedProvider);
    final currentCliId = accountSel != null && sandboxBuckets.isNotEmpty
        ? 'local:$selectedProvider@$accountSel'
        : () {
            final id = current?.id ?? widget.selectedModel;
            return 'local:${_providerKeyOfModel(id)}';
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

    final locked = _isComposerLocked || _isPmControlsLocked;
    // Màu chủ đạo của hãng (Claude/Codex/Antigravity) hoặc token `tertiary` cho opencode
    final isOpencode = isOpencodeModelId(widget.selectedModel);
    final brand = isOpencode ? null : AiBrand.ofModel(widget.selectedModel);
    final brandColor = isOpencode
        ? colorScheme.tertiary
        : (brand?.color ?? colorScheme.primary);
    final hasBrandAccent = isOpencode || brand != null;
    final name = ConstrainedBox(
      constraints: BoxConstraints(maxWidth: isMobile ? 112 : 200),
      child: Text(
        groupLabel,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: textTheme.labelSmall?.copyWith(
          fontSize: compact ? 11 : null,
          fontWeight: compact ? FontWeight.w700 : FontWeight.w800,
          color: hasBrandAccent ? brandColor : colorScheme.onSurface,
        ),
      ),
    );
    final modelPicker = PopupMenuButton<String>(
      key: const Key('model-selector-button'),
      enabled: !locked,
      tooltip: currentCli == null
          ? 'Chọn model: Claude Code CLI, Antigravity (agy), Codex hoặc opencode'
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
        if (_isComposerLocked ||
            _isPmControlsLocked ||
            _openedMenuToken != _conversationActionToken) {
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
          // nếu không thẻ Agy/Claude/Codex · <tên> không có nguồn quota và hiện `—`
          fetchAccountQuota: _fetchAccountQuota,
          // Số đang hiện ở thanh đầu chat của tài khoản đang chọn: thẻ giữ số này cho tới khi có số mới
          seedReports: _activeSandboxSeedReports,
        ),
      ],
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Mobile hoặc khung chat hẹp: bỏ icon để cụm model nhỏ gọn, nhường chỗ cho quota
          if (!compact) ...[
            if (isOpencode)
              OpencodeBrandIcon(size: 14, color: brandColor)
            else if (brand != null)
              AiBrandIcon(brand: brand, size: 14)
            else
              Icon(Icons.memory_rounded, size: 13.5, color: brandColor),
            const SizedBox(width: 5),
          ],
          if (compact) Flexible(child: name) else name,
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
          if (compact) Flexible(child: modelPicker) else modelPicker,
          if (current != null && current.hasEffortChoices) ...[
            SizedBox(width: compact ? 2 : 4),
            PopupMenuButton<String>(
              key: const Key('model-effort-selector-button'),
              enabled: !locked,
              tooltip:
                  'Mức suy luận ${effort != null ? ModelGroup.effortLabel(effort) : (isOpencode ? 'Mặc định' : ModelGroup.effortLabel(kDefaultModelEffort))}',
              onOpened: () => _openedMenuToken = _conversationActionToken,
              onSelected: (modelId) {
                if (_isComposerLocked ||
                    _isPmControlsLocked ||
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
                      option.effort == null && isOpencode
                          ? 'Mặc định'
                          : ModelGroup.effortLabel(option.effort ?? ''),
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
                  horizontal: compact ? 5 : 7,
                  vertical: compact ? 1 : 2,
                ),
                decoration: BoxDecoration(
                  color: brandColor.withAlpha(28),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: compactEffort
                    ? Icon(Icons.tune_rounded, size: 14, color: brandColor)
                    : Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            effort != null
                                ? ModelGroup.effortLabel(effort)
                                : (isOpencode
                                      ? 'Mặc định'
                                      : ModelGroup.effortLabel(
                                          kDefaultModelEffort,
                                        )),
                            style: textTheme.labelSmall?.copyWith(
                              fontSize: compact ? 10.5 : null,
                              fontWeight: FontWeight.w800,
                              color: brandColor,
                            ),
                          ),
                          Icon(
                            Icons.arrow_drop_down_rounded,
                            size: 15,
                            color: brandColor,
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

  /// Tài khoản sandbox đang dùng cho thanh quota đầu chat (model `agy:*`, `claude-cli:*` hoặc `codex:*`).
  /// `null` nghĩa là dùng quota theo provider thông thường của tài khoản chính.
  String? get _activeSandboxQuotaAccountId {
    final raw = (widget.agyAccountId ?? '').trim();
    if (raw.isEmpty || raw == 'main') return null;
    final model =
        widget.selectedModel.isNotEmpty && widget.selectedModel != 'default'
        ? widget.selectedModel
        : widget.quotaModel;
    if (!modelSupportsAccount(model)) return null;
    return raw;
  }

  /// Phạm vi quota (`agy`, `claude`, `codex`) của tài khoản sandbox đang chọn
  String get _activeSandboxQuotaScope =>
      _quotaProvider.isEmpty ? kQuotaProviderAgy : _quotaProvider;

  /// Nhãn tài khoản sandbox [accountId] của CLI [scope] (từ danh sách model sandbox); rỗng nếu không biết
  String _sandboxAccountLabel(String scope, String accountId) {
    for (final source in _sandboxSources) {
      if (source.provider != scope) continue;
      for (final set in source.sets) {
        if (set.accountId == accountId) return set.label;
      }
    }
    return '';
  }

  AgySandboxRepository get _sandboxRepo =>
      widget.agySandboxRepository ??
      (_defaultSandboxRepo ??= AgySandboxRepositoryImpl(
        AppDependencies.socket,
      ));

  QuotaAccountRepository get _quotaRepo =>
      widget.quotaRepository ?? AppDependencies.quota;

  /// Đọc quota của một tài khoản sandbox: agy qua `AgySandboxRepository`, Claude/Codex qua
  /// `GET /api/quota/<provider>?accountId=`.
  Future<QuotaReport?> _fetchAccountQuota(String scope, String accountId) {
    final server = widget.serverBaseUrl.trim();
    if (scope == kQuotaProviderAgy) {
      return _sandboxRepo.fetchQuota(server, accountId);
    }
    return _quotaRepo.fetchProviderForAccount(server, scope, accountId);
  }

  /// Số quota đang hiện ở thanh đầu chat của tài khoản sandbox đang chọn, khóa theo `<scope>@<tài khoản>`
  Map<String, QuotaReport> get _activeSandboxSeedReports {
    final sbId = _activeSandboxQuotaAccountId;
    final report = _sandboxQuotaReport;
    if (sbId == null ||
        report == null ||
        report.loading ||
        _sandboxQuotaAccountId != sbId ||
        _sandboxQuotaScope != _activeSandboxQuotaScope) {
      return const {};
    }
    return {'$_activeSandboxQuotaScope@$sbId': report};
  }

  /// Báo cáo quota cho thanh đầu chat. Khi đang chọn tài khoản sandbox tuyệt đối không rơi về số của Main.
  QuotaReport? get _activeQuotaReport {
    if (_quotaProvider == kOpencodeProvider) {
      return const QuotaReport(
        provider: kOpencodeProvider,
        groups: [],
        error: 'Không có dữ liệu quota',
      );
    }
    final sbId = _activeSandboxQuotaAccountId;
    if (sbId != null) {
      return _sandboxQuotaAccountId == sbId &&
              _sandboxQuotaScope == _activeSandboxQuotaScope
          ? _sandboxQuotaReport
          : QuotaReport.loading(_activeSandboxQuotaScope);
    }
    return widget.quotaReports[_quotaProvider];
  }

  /// Tải quota một lần cho tài khoản sandbox đang chọn (không polling bằng Timer).
  Future<void> _refreshSandboxQuotaIfNeeded({
    bool force = false,
    bool allowSetState = true,
  }) async {
    final sbId = _activeSandboxQuotaAccountId;
    final scope = _activeSandboxQuotaScope;
    if (sbId == null) {
      if (_sandboxQuotaAccountId != null || _sandboxQuotaReport != null) {
        _sandboxQuotaSeq++;
        void clear() {
          _sandboxQuotaAccountId = null;
          _sandboxQuotaScope = null;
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
    if (!force &&
        _sandboxQuotaAccountId == sbId &&
        _sandboxQuotaScope == scope) {
      return;
    }

    final seq = ++_sandboxQuotaSeq;
    final server = widget.serverBaseUrl.trim();
    if (server.isEmpty) {
      void missing() {
        _sandboxQuotaAccountId = sbId;
        _sandboxQuotaScope = scope;
        _sandboxQuotaReport = QuotaReport.missing(
          scope,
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
          _sandboxQuotaAccountId == sbId &&
          _sandboxQuotaScope == scope &&
          _sandboxQuotaReport != null;
      _sandboxQuotaAccountId = sbId;
      _sandboxQuotaScope = scope;
      if (!keep) _sandboxQuotaReport = QuotaReport.loading(scope);
    }

    if (allowSetState) {
      _applyState(begin);
    } else {
      begin();
    }

    QuotaReport? fetched;
    try {
      fetched = await _fetchAccountQuota(scope, sbId);
    } catch (_) {
      fetched = QuotaReport.missing(
        scope,
        'Không đọc được quota tài khoản sandbox',
      );
    }
    if (!mounted || seq != _sandboxQuotaSeq) return;

    final next = fetched == null
        ? QuotaReport.missing(
            scope,
            'Không lấy được dữ liệu quota tài khoản sandbox',
          )
        : (!fetched.hasData && fetched.error.trim().isEmpty
              ? QuotaReport.missing(
                  scope,
                  'Tài khoản sandbox chưa có dữ liệu quota',
                )
              : fetched);
    _applyState(() => _sandboxQuotaReport = next);
  }

  /// Provider của thanh quota, luôn lấy theo model đang chọn ở chatbox
  /// Fallback về `quotaScope` nếu chưa chọn model.
  String get _quotaProvider {
    if (widget.selectedModel.isNotEmpty && widget.selectedModel != 'default') {
      if (isOpencodeModelId(widget.selectedModel)) return kOpencodeProvider;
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
    if (provider == kOpencodeProvider) {
      return (
        primaryGroup: null,
        fiveHourBucket: null,
        error: 'Không có dữ liệu quota',
      );
    }
    final error = report == null
        ? 'Chưa lấy được dữ liệu quota'
        : (report.error.isEmpty ? 'Không có dữ liệu quota' : report.error);
    final groups = (report?.groups ?? const <ModelQuotaGroup>[])
        .where((g) => g.buckets.isNotEmpty)
        .toList();
    if (provider == kQuotaProviderClaude || provider == kQuotaProviderCodex) {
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
    final limit = resolveModelContextLimit(
      widget.modelContextLimits,
      widget.selectedModel,
      session?.contextModel,
    );
    if (tokens <= 0 || limit <= 0) return const SizedBox.shrink();

    final ratio = (tokens / limit).clamp(0.0, 1.0).toDouble();
    final pct = ratio * 100;
    final color = pct >= 90
        ? colorScheme.error
        : pct >= 70
        ? context.status.warning
        : colorScheme.onSurfaceVariant;
    final borderColor = MediaQuery.highContrastOf(context)
        ? colorScheme.outline
        : colorScheme.outlineVariant.withAlpha(160);
    final onTap = widget.onOpenContextUsage;

    final tooltip = onTap != null
        ? 'Context đang dùng: $tokens / $limit token (${pct.toStringAsFixed(0)}%) — Bấm để xem Cửa sổ ngữ cảnh'
        : 'Context đang dùng: $tokens / $limit token (${pct.toStringAsFixed(0)}%)';

    // Mobile: chỉ hiện phần trăm để nhường chỗ cho thanh quota
    if (compact) {
      return Padding(
        padding: const EdgeInsets.only(right: 6),
        child: Tooltip(
          message: tooltip,
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              key: const Key('composer-context-chip'),
              borderRadius: BorderRadius.circular(8),
              onTap: onTap,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: borderColor),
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
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Tooltip(
        message: tooltip,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            key: const Key('composer-context-chip'),
            borderRadius: BorderRadius.circular(8),
            onTap: onTap,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: borderColor),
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
        !_isSyncLocked;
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

    Widget quota({bool showReset = true, bool narrow = false}) => InkWell(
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
                      _quotaProvider == kOpencodeProvider
                          ? ((isMobile || narrow)
                                ? 'Không có quota'
                                : 'Không có dữ liệu quota')
                          : (quotaLoading ? 'Quota…' : 'Quota —'),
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
              narrow: narrow,
            ),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final scaledWidth =
            constraints.maxWidth /
            (MediaQuery.textScalerOf(context).scale(10) / 10);
        final isNarrow = scaledWidth < 380;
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
          final tight = isMobile || isNarrow;
          return Padding(
            padding: EdgeInsets.symmetric(
              horizontal: tight ? 2 : 4,
              vertical: tight ? 1 : 2,
            ),
            child: Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: tight ? 4 : 6,
              runSpacing: tight ? 2 : 4,
              children: [
                _buildModelSelector(
                  colorScheme,
                  textTheme,
                  isMobile,
                  narrow: isNarrow,
                  compactEffort: isNarrow && scaledWidth < 220,
                ),
                _buildContextChip(colorScheme, textTheme, compact: true),
                _buildRetryConfigButton(context),
                quota(showReset: !isMobile && !isNarrow, narrow: isNarrow),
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
    bool narrow = false,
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
      final labelText = Text(
        '$label ${pct == null ? '—' : '${pct.round()}%'}${reset != null ? ' ($reset)' : ''}',
        maxLines: narrow ? 1 : null,
        overflow: narrow ? TextOverflow.ellipsis : null,
        style: textTheme.labelSmall?.copyWith(
          fontFamily: 'monospace',
          fontSize: 10.5,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      );
      return Tooltip(
        message: tooltip,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            dot,
            const SizedBox(width: 4),
            if (narrow) Flexible(child: labelText) else labelText,
          ],
        ),
      );
    }

    final Widget strip = narrow && !isMobile
        ? Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 2,
            children: [
              badge('Tuần', weeklyBucket),
              badge('5h', fiveHourBucket),
            ],
          )
        : Row(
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
          );

    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: isMobile || narrow ? 0 : 4,
        vertical: isMobile || narrow ? 1 : 2,
      ),
      child: strip,
    );
  }

  /// Bảng chi tiết quota theo model đang chọn ở chatbox.
  /// Provider chưa có dữ liệu vẫn hiện mục với lý do.
  void _showQuotaSheet(BuildContext context) {
    final sbId = _activeSandboxQuotaAccountId;
    if (sbId != null) {
      final scope = _activeSandboxQuotaScope;
      // Claude/Codex: tiêu đề nêu đúng tài khoản (`Claude · Work`); agy giữ tiêu đề như trước
      final accountLabel = scope == kQuotaProviderAgy
          ? ''
          : _sandboxAccountLabel(scope, sbId);
      showQuotaDetailSheet(
        context,
        [
          _activeQuotaReport ??
              QuotaReport.missing(
                scope,
                'Chưa lấy được dữ liệu quota tài khoản sandbox',
              ),
        ],
        onRecheckAgyVerification: widget.onRecheckAgyVerification,
        accountLabel: accountLabel,
      );
      return;
    }
    final providers = _quotaProvider.isEmpty
        ? const [kQuotaProviderAgy, kQuotaProviderClaude, kQuotaProviderCodex]
        : [_quotaProvider];
    showQuotaDetailSheet(context, [
      for (final p in providers)
        if (p == kOpencodeProvider)
          const QuotaReport(
            provider: kOpencodeProvider,
            groups: [],
            error: 'Không có dữ liệu quota',
          )
        else
          widget.quotaReports[p] ?? QuotaReport.missing(p),
    ], onRecheckAgyVerification: widget.onRecheckAgyVerification);
  }
}

class _CliModelBucket {
  const _CliModelBucket({
    required this.id,
    required this.label,
    required this.provider,
    required this.groups,
    this.accountId,
  });

  final String id;
  final String label;
  final String provider;
  final List<ModelGroup> groups;

  /// Tài khoản sandbox của nhóm này (agy, Claude Code hoặc Codex); null với tài khoản chính
  final String? accountId;

  String get quotaScope {
    if (accountId != null) return '$provider@$accountId';
    return provider;
  }

  bool get isOpencode => provider == kOpencodeProvider;

  /// Hãng của CLI (màu chủ đạo + biểu tượng); `agy` và provider lạ (trừ `opencode`) là Antigravity.
  AiBrand get brand => AiBrand.ofProviderKey(provider) ?? AiBrand.antigravity;

  Color accentColor(ColorScheme colorScheme) =>
      isOpencode ? colorScheme.tertiary : brand.color;

  Widget buildIcon(ColorScheme colorScheme, {double size = 14, Color? color}) =>
      isOpencode
      ? OpencodeBrandIcon(size: size, color: color ?? colorScheme.tertiary)
      : AiBrandIcon(brand: brand, size: size, color: color);
}

/// Nội dung popup chọn model 2 bậc bên trong `PopupMenuButton`:
/// - Bậc 1: danh sách CLI (`Claude`, `Agy`, `Codex`).
/// - Bậc 2: danh sách model của CLI đã chọn (kèm nút quay lại bậc 1).
class _TwoStepModelMenuEntry extends PopupMenuEntry<String> {
  const _TwoStepModelMenuEntry({
    required this.buckets,
    required this.quotaReports,
    required this.serverBaseUrl,
    required this.selectedGroupId,
    required this.currentCliId,
    this.fetchAccountQuota,
    this.seedReports = const {},
  });

  final List<_CliModelBucket> buckets;
  final Map<String, QuotaReport> quotaReports;
  final String serverBaseUrl;
  final String? selectedGroupId;
  final String? currentCliId;

  /// Đọc quota của từng tài khoản sandbox theo CLI (`GET /api/quota/<provider>?accountId=`)
  final Future<QuotaReport?> Function(String scope, String accountId)?
  fetchAccountQuota;

  /// Số quota đã có của tài khoản sandbox (khóa `<provider>@<tài khoản>`), hiện tạm khi thẻ đang tải số mới
  final Map<String, QuotaReport> seedReports;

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
    // Chỉ có 1 CLI khả dụng: mở thẳng danh sách model
    if (widget.buckets.length == 1) {
      _activeCliId = widget.buckets.first.id;
      return;
    }
    _reports.addAll(widget.quotaReports);
    if (widget.serverBaseUrl.isEmpty) return;

    // Popup có route riêng. Chỉ tải một lần khi mở, không chờ từng provider.
    Future<QuotaSnapshot?>? local;
    for (final bucket in widget.buckets) {
      final scope = bucket.quotaScope;
      if (bucket.isOpencode) {
        _reports[scope] = const QuotaReport(
          provider: kOpencodeProvider,
          groups: [],
          error: 'Không có dữ liệu quota',
        );
        continue;
      }
      // Có số cũ thì giữ hiện cho tới khi số mới về, không nháy "đang tải"
      _reports.putIfAbsent(
        scope,
        () => widget.seedReports[scope] ?? QuotaReport.loading(scope),
      );
      final Future<QuotaReport?> request;
      if (bucket.accountId != null) {
        final fetch = widget.fetchAccountQuota;
        request = fetch == null
            ? Future.value(null)
            : fetch(bucket.provider, bucket.accountId!);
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
    final accent = bucket.accentColor(colorScheme);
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
              bucket.buildIcon(colorScheme, size: 17),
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
                              color: isCurrent ? accent : colorScheme.onSurface,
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
                child: bucket.isOpencode
                    ? Tooltip(
                        message: 'Không có dữ liệu quota',
                        child: Text(
                          'Không có quota',
                          key: Key('cli-quota-none-${bucket.id}'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.right,
                          style: textTheme.labelSmall?.copyWith(
                            fontSize: 10.5,
                            color: colorScheme.onSurfaceVariant,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      )
                    : Row(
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
    final accent = bucket.accentColor(colorScheme);
    final canGoBack = widget.buckets.length > 1;
    final headerContent = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      child: Row(
        children: [
          if (canGoBack) ...[
            Icon(Icons.arrow_back_rounded, size: 16, color: accent),
            const SizedBox(width: 8),
          ],
          bucket.buildIcon(colorScheme, size: 15),
          const SizedBox(width: 8),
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

    final modelItems = <Widget>[];
    if (bucket.isOpencode) {
      String? lastPid;
      for (final group in bucket.groups) {
        final pid = opencodeProviderIdOf(group.id);
        final groupKey = pid.isEmpty ? kOpencodeProvider : pid;
        if (groupKey != lastPid) {
          lastPid = groupKey;
          modelItems.add(
            Padding(
              key: Key('opencode-provider-header-$groupKey'),
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 2),
              child: Text(
                opencodeProviderLabel(groupKey),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.labelSmall?.copyWith(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          );
        }
        modelItems.add(_buildModelRow(colorScheme, textTheme, bucket, group));
      }
    } else {
      for (final group in bucket.groups) {
        modelItems.add(_buildModelRow(colorScheme, textTheme, bucket, group));
      }
    }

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
        ...modelItems,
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
    final accent = bucket.accentColor(colorScheme);
    return InkWell(
      key: Key('model-option-${group.id}'),
      onTap: () => Navigator.of(context).pop(group.id),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          children: [
            bucket.buildIcon(
              colorScheme,
              size: 15,
              color: isCurrent ? accent : accent.withValues(alpha: 0.7),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                group.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: textTheme.bodyMedium?.copyWith(
                  fontWeight: isCurrent ? FontWeight.w800 : FontWeight.w500,
                  color: isCurrent ? accent : null,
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
