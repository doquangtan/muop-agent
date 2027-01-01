import 'dart:async';

import 'package:muop_agent/core/theme/ai_brand.dart';
import 'package:muop_agent/core/widgets/ai_brand_icon.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/account_model.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/delegation_model_picker.dart';

/// Lý do mặc định khi người dùng không sửa ô lý do đổi điều phối viên.
const String kDefaultCoordinatorSwitchReason =
    'Điều phối viên cũ không tiếp tục được (hết quota)';

/// Thứ tự CLI trong bảng Đổi điều phối viên: Claude → Agy → Codex → opencode.
enum _CoordinatorCli {
  claude('claude-cli:', 'Claude', 'Claude (CLI)'),
  agy('agy:', 'Agy', 'Antigravity (agy)'),
  codex('codex:', 'Codex', 'OpenAI Codex'),
  opencode(kOpencodeModelPrefix, 'opencode', 'opencode');

  const _CoordinatorCli(this.prefix, this.shortLabel, this.fullLabel);

  final String prefix;
  final String shortLabel;
  final String fullLabel;

  AiBrand? get brand => switch (this) {
    claude => AiBrand.claude,
    agy => AiBrand.antigravity,
    codex => AiBrand.codex,
    opencode => null,
  };

  static _CoordinatorCli? fromModelId(String id) {
    final trimmed = id.trim();
    if (isOpencodeModelId(trimmed)) return _CoordinatorCli.opencode;
    for (final cli in _CoordinatorCli.values) {
      if (trimmed.startsWith(cli.prefix)) return cli;
    }
    return null;
  }
}

/// Callback sau khi máy chủ xác nhận đổi điều phối viên và client đã đối soát xong.
typedef CoordinatorSwitchedCallback = void Function(
  String model,
  PmPlan? plan,
  PmModeStatus? pmMode,
);

/// Callback đối soát sau thao tác thất bại/timeout (giữ bảng mở).
typedef CoordinatorReconciledCallback = void Function(
  PmPlan? plan,
  PmModeStatus? pmMode,
);

/// Mở bảng **Đổi điều phối viên** dạng modal bottom sheet (chỉ mở khi người dùng chủ động bấm nút).
Future<CoordinatorSwitchResult?> showCoordinatorSwitchSheet(
  BuildContext context, {
  required String serverAddress,
  required String conversationId,
  String currentModel = '',
  DelegationRepository repository = const DelegationRepository(),
  DelegationModelMeta? initialMeta,
  String defaultReason = kDefaultCoordinatorSwitchReason,
  CoordinatorSwitchedCallback? onSwitched,
  CoordinatorReconciledCallback? onReconciled,
}) {
  return showModalBottomSheet<CoordinatorSwitchResult>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) => CoordinatorSwitchSheet(
      serverAddress: serverAddress,
      conversationId: conversationId,
      currentModel: currentModel,
      repository: repository,
      initialMeta: initialMeta,
      defaultReason: defaultReason,
      onSwitched: onSwitched,
      onReconciled: onReconciled,
    ),
  );
}

/// Bảng 3 bước để đổi điều phối viên PM khi kế hoạch đang hoạt động:
/// 1. Chọn CLI (`Claude`, `Agy`, `Codex`) — CLI không có model bị mờ kèm `'chưa đăng nhập'`.
/// 2. Chọn model của CLI đó.
/// 3. Chọn mức suy nghĩ (giữ mức hiện tại nếu có, không thì `medium`).
///
/// Tuân thủ AGENTS.md mục 00:
/// - Phản hồi bận ngay khi bấm (`Đang dừng điều phối viên cũ và chuyển ngữ cảnh…`), khóa nút.
/// - Chỉ đóng/đổi model khi máy chủ xác nhận.
/// - Sau thao tác (cả thành công và lỗi/timeout) luôn đối soát `GET plan` + `GET pm-mode`.
/// - Lỗi/timeout giữ bảng mở, báo lỗi tiếng Việt, tắt trạng thái bận để thử lại.
class CoordinatorSwitchSheet extends StatefulWidget {
  const CoordinatorSwitchSheet({
    super.key,
    required this.serverAddress,
    required this.conversationId,
    this.currentModel = '',
    this.repository = const DelegationRepository(),
    this.initialMeta,
    this.defaultReason = kDefaultCoordinatorSwitchReason,
    this.onSwitched,
    this.onReconciled,
  });

  final String serverAddress;
  final String conversationId;
  final String currentModel;
  final DelegationRepository repository;
  final DelegationModelMeta? initialMeta;
  final String defaultReason;
  final CoordinatorSwitchedCallback? onSwitched;
  final CoordinatorReconciledCallback? onReconciled;

  @override
  State<CoordinatorSwitchSheet> createState() => _CoordinatorSwitchSheetState();
}

class _CoordinatorSwitchSheetState extends State<CoordinatorSwitchSheet> {
  late final TextEditingController _reasonCtrl = TextEditingController(
    text: widget.defaultReason,
  );

  bool _loadingMeta = false;
  String _metaError = '';
  bool _submitting = false;
  String _error = '';

  List<String> _levels = kFallbackEffortLevels;
  Map<String, String> _labels = const {};
  Map<String, String> _accountLabels = const {};
  Map<_CoordinatorCli, List<ModelGroup>> _groupsByCli = const {};
  _CoordinatorCli? _selectedCli;
  String? _selectedGroupId;
  String? _selectedOptionId;
  String? _preferredEffort;

  // Giữ mã clientMessageId cho cùng một tổ hợp (model, reason) để tránh gửi trùng khi retry sau timeout.
  String? _pendingAttemptKey;
  String? _pendingClientMessageId;

  @override
  void initState() {
    super.initState();
    final meta = widget.initialMeta;
    if (meta != null) {
      _applyMeta(meta, notify: false);
    } else {
      unawaited(_loadMeta());
    }
  }

  @override
  void dispose() {
    _reasonCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadMeta() async {
    if (_loadingMeta) return;
    setState(() {
      _loadingMeta = true;
      _metaError = '';
    });
    final meta = await widget.repository.fetchModelMeta(widget.serverAddress);
    if (!mounted) return;
    _applyMeta(meta, notify: true);
  }

  void _applyMeta(DelegationModelMeta meta, {required bool notify}) {
    final levels = resolveEffortLevels(meta.effortLevels);
    final usableModels = meta.models
        .map((m) => m.trim())
        .where((m) => m.isNotEmpty)
        .toList();
    final groupsByCli = {
      for (final cli in _CoordinatorCli.values)
        cli: cli == _CoordinatorCli.opencode
            ? sortModelGroupsForSelection(
                groupModelsWithAccounts(
                  usableModels.where(isOpencodeModelId),
                  meta.labels,
                  effortLevels: levels,
                  accountLabels: meta.accountLabels,
                ),
              )
            : groupModelsWithAccounts(
                usableModels.where((m) => m.startsWith(cli.prefix)),
                meta.labels,
                effortLevels: levels,
                accountLabels: meta.accountLabels,
              ),
    };
    final currentParsed = widget.currentModel.trim().isEmpty
        ? null
        : parseModelId(
            splitSandboxModel(widget.currentModel).base,
            levels: levels,
          );
    final initialEffort = currentParsed?.effort;

    _CoordinatorCli? initialCli;
    final currentCli = _CoordinatorCli.fromModelId(widget.currentModel);
    if (currentCli != null &&
        (groupsByCli[currentCli] ?? const []).isNotEmpty) {
      initialCli = currentCli;
    } else {
      for (final cli in _CoordinatorCli.values) {
        if ((groupsByCli[cli] ?? const []).isNotEmpty) {
          initialCli = cli;
          break;
        }
      }
    }

    String? initialGroupId;
    String? initialOptionId;
    if (initialCli != null) {
      final groups = groupsByCli[initialCli] ?? const [];
      ModelGroup? chosenGroup;
      if (currentParsed != null && initialCli == currentCli) {
        for (final g in groups) {
          if (g.id == currentParsed.groupId) {
            chosenGroup = g;
            break;
          }
        }
      }
      chosenGroup ??= groups.isNotEmpty ? groups.first : null;
      if (chosenGroup != null) {
        initialGroupId = chosenGroup.id;
        initialOptionId = chosenGroup
            .preferredOption(currentEffort: initialEffort)
            .id;
      }
    }

    final hasAny = groupsByCli.values.any((list) => list.isNotEmpty);
    void apply() {
      _loadingMeta = false;
      _metaError = hasAny
          ? ''
          : 'Chưa có model điều phối khả dụng. Hãy đăng nhập Claude, Agy, Codex hoặc opencode rồi thử lại.';
      _levels = levels;
      _labels = meta.labels;
      _accountLabels = meta.accountLabels;
      _groupsByCli = groupsByCli;
      _preferredEffort = initialEffort;
      _selectedCli = initialCli;
      _selectedGroupId = initialGroupId;
      _selectedOptionId = initialOptionId;
    }

    if (notify) {
      setState(apply);
    } else {
      apply();
    }
  }

  void _selectCli(_CoordinatorCli cli) {
    if (_submitting) return;
    final groups = _groupsByCli[cli] ?? const [];
    if (groups.isEmpty) return;
    final group = groups.first;
    final opt = group.preferredOption(currentEffort: _preferredEffort);
    setState(() {
      _selectedCli = cli;
      _selectedGroupId = group.id;
      _selectedOptionId = opt.id;
      _error = '';
    });
  }

  void _selectGroup(ModelGroup group) {
    if (_submitting) return;
    final opt = group.preferredOption(currentEffort: _preferredEffort);
    setState(() {
      _selectedGroupId = group.id;
      _selectedOptionId = opt.id;
      _error = '';
    });
  }

  void _selectOption(ModelOption opt) {
    if (_submitting) return;
    setState(() {
      _selectedOptionId = opt.id;
      _preferredEffort = opt.effort;
      _error = '';
    });
  }

  ModelGroup? get _currentGroup {
    final cli = _selectedCli;
    if (cli == null) return null;
    final groups = _groupsByCli[cli] ?? const [];
    for (final g in groups) {
      if (g.id == _selectedGroupId) return g;
    }
    return groups.isNotEmpty ? groups.first : null;
  }

  String _clientMessageIdFor(String model, String reason) {
    final key = '${widget.conversationId}|$model|$reason';
    if (_pendingAttemptKey == key && _pendingClientMessageId != null) {
      return _pendingClientMessageId!;
    }
    final id = 'sw-${DateTime.now().microsecondsSinceEpoch}';
    _pendingAttemptKey = key;
    _pendingClientMessageId = id;
    return id;
  }

  Future<void> _submit() async {
    final model = _selectedOptionId?.trim() ?? '';
    if (_submitting || model.isEmpty) return;
    final reason = _reasonCtrl.text.trim();
    final clientMessageId = _clientMessageIdFor(model, reason);

    // Quy tắc 00 #1: phản hồi ngay trong cùng khung hình, khóa toàn bộ nút liên quan.
    setState(() {
      _submitting = true;
      _error = '';
    });

    final result = await widget.repository.switchCoordinator(
      widget.serverAddress,
      conversationId: widget.conversationId,
      model: model,
      reason: reason,
      clientMessageId: clientMessageId,
    );
    if (!mounted) return;

    // Quy tắc 00 #4: luôn đối soát cả plan lẫn pm-mode sau thao tác (thành công hay lỗi/timeout).
    final planFuture = widget.repository.fetchLatestPlan(
      widget.serverAddress,
      parentConversationId: widget.conversationId,
    );
    final pmModeFuture = widget.repository.fetchPmMode(
      widget.serverAddress,
      widget.conversationId,
    );
    final freshPlan = await planFuture;
    final freshPmMode = await pmModeFuture;
    if (!mounted) return;

    if (!result.ok) {
      // Quy tắc 00 #5: lỗi/timeout tắt trạng thái bận, giữ bảng mở, báo lỗi tiếng Việt.
      setState(() {
        _submitting = false;
        _error = (result.error ?? '').trim().isNotEmpty
            ? result.error!.trim()
            : 'Không đổi được điều phối viên.';
      });
      widget.onReconciled?.call(freshPlan, freshPmMode);
      return;
    }

    _pendingAttemptKey = null;
    _pendingClientMessageId = null;
    final confirmedModel = result.model.trim().isNotEmpty
        ? result.model.trim()
        : model;
    final confirmedPlan = freshPlan ?? result.plan;
    widget.onSwitched?.call(confirmedModel, confirmedPlan, freshPmMode);

    final confirmed = CoordinatorSwitchResult(
      ok: true,
      conversationId: result.conversationId,
      model: confirmedModel,
      plan: confirmedPlan,
      stopped: result.stopped,
      duplicate: result.duplicate,
    );

    final navigator = Navigator.of(context);
    if (navigator.canPop()) {
      navigator.pop(confirmed);
    } else {
      setState(() => _submitting = false);
    }
  }

  String _currentModelLabel() {
    final raw = widget.currentModel.trim();
    if (raw.isEmpty) return 'Chưa xác định';
    final split = splitSandboxModel(raw);
    final display = formatModelDisplay(
      split.base,
      labels: _labels,
      effortLevels: _levels,
    );
    final cli = _CoordinatorCli.fromModelId(raw);
    if (display.isEmpty) return raw;
    if (cli == null) return display;
    final tag = split.account == null
        ? ''
        : ' · ${accountDisplayLabel(split.account!, _accountLabels)}';
    return '${cli.shortLabel} · $display$tag';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = reduceMotionOf(context);
    final animDur = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 200);
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final maxHeight = MediaQuery.sizeOf(context).height * 0.88;

    return PopScope(
      canPop: !_submitting,
      child: SafeArea(
        key: const Key('coordinator-switch-sheet'),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(20, 4, 20, 20 + bottomInset),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                // Tiêu đề + model điều phối hiện tại
                Row(
                  children: [
                    Icon(
                      Icons.switch_account_rounded,
                      size: 22,
                      color: scheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Đổi điều phối viên',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Container(
                  key: const Key('coordinator-current-model'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.surfaceContainerHighest.withValues(
                      alpha: 0.45,
                    ),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: scheme.outlineVariant.withValues(alpha: 0.5),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.person_pin_circle_outlined,
                        size: 16,
                        color: scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Hiện tại: ${_currentModelLabel()}',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.bodySmall?.copyWith(
                            color: scheme.onSurface,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),

                if (_loadingMeta)
                  const Padding(
                    key: Key('coordinator-meta-loading'),
                    padding: EdgeInsets.symmetric(vertical: 24),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        ThrottledSpinner(size: 18, strokeWidth: 2),
                        SizedBox(width: 10),
                        Flexible(child: Text('Đang tải danh sách model…')),
                      ],
                    ),
                  )
                else if (_metaError.isNotEmpty)
                  Container(
                    key: const Key('coordinator-meta-error'),
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: scheme.errorContainer.withValues(alpha: 0.45),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: scheme.error.withValues(alpha: 0.45),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _metaError,
                          style: textTheme.bodySmall?.copyWith(
                            color: scheme.onErrorContainer,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Align(
                          alignment: Alignment.centerRight,
                          child: OutlinedButton.icon(
                            key: const Key('coordinator-meta-retry'),
                            onPressed: _loadMeta,
                            icon: const Icon(Icons.refresh_rounded, size: 16),
                            label: const Text('Thử lại'),
                          ),
                        ),
                      ],
                    ),
                  )
                else
                  ..._buildPickerBody(context, animDur),
              ],
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _buildPickerBody(BuildContext context, Duration animDur) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final cli = _selectedCli;
    final groups = cli == null
        ? const <ModelGroup>[]
        : (_groupsByCli[cli] ?? const <ModelGroup>[]);
    final group = _currentGroup;
    final selectedId = _selectedOptionId;
    final selectedDisplay = selectedId == null
        ? null
        : modelDisplayOf(
            selectedId,
            labels: _labels,
            effortLevels: _levels,
            accountLabels: _accountLabels,
          );

    return [
      // Bước 1: Chọn CLI [Claude, Agy, Codex, opencode]
      const _StepHeader(step: '1', label: 'Chọn CLI'),
      const SizedBox(height: 8),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final p in _CoordinatorCli.values)
            () {
              final count = (_groupsByCli[p] ?? const []).length;
              final available = count > 0;
              final isSelected = cli == p;
              final color = p.brand?.color ?? opencodeBrandColor(context);
              final chipLabel = available
                  ? '${p.shortLabel} ($count)'
                  : '${p.shortLabel} · chưa đăng nhập';
              return Opacity(
                opacity: available ? 1.0 : 0.65,
                child: ChoiceChip(
                  key: ValueKey('coordinator-cli-${p.name}'),
                  avatar: ProviderBrandIcon(
                    providerKey: p.name,
                    size: 15,
                    color: color,
                  ),
                  label: Text(
                    chipLabel,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: color,
                      fontWeight: isSelected ? FontWeight.w800 : null,
                    ),
                  ),
                  selectedColor: color.withValues(alpha: 0.18),
                  side: BorderSide(
                    color: color.withValues(alpha: isSelected ? 0.7 : 0.3),
                  ),
                  selected: isSelected && available,
                  onSelected: (available && !_submitting)
                      ? (_) => _selectCli(p)
                      : null,
                ),
              );
            }(),
        ],
      ),
      const SizedBox(height: 16),

      // Bước 2: Chọn Model
      _StepHeader(
        step: '2',
        label: cli == null ? 'Chọn model' : 'Chọn model (${cli.fullLabel})',
      ),
      const SizedBox(height: 8),
      DropdownButtonFormField<String>(
        key: ValueKey('coordinator-model-dropdown-${cli?.name ?? 'none'}'),
        initialValue: group?.id,
        isExpanded: true,
        decoration: InputDecoration(
          isDense: true,
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 12,
          ),
        ),
        items: [
          for (final g in groups)
            DropdownMenuItem(
              value: g.id,
              child: Text(
                cli == _CoordinatorCli.opencode
                    ? '${opencodeProviderLabel(opencodeProviderIdOf(g.id))} · ${g.label}'
                    : g.label,
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
        onChanged: _submitting
            ? null
            : (gid) {
                if (gid == null) return;
                for (final g in groups) {
                  if (g.id == gid) {
                    _selectGroup(g);
                    break;
                  }
                }
              },
      ),
      const SizedBox(height: 16),

      // Bước 3: Chọn mức suy nghĩ
      const _StepHeader(step: '3', label: 'Chọn mức suy nghĩ'),
      const SizedBox(height: 8),
      if (group != null)
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final opt in group.options)
              ChoiceChip(
                key: ValueKey('coordinator-option-${opt.id}'),
                label: Text(
                  opt.effort == null
                      ? 'Mặc định'
                      : ModelGroup.effortLabel(opt.effort!),
                ),
                selected: selectedId == opt.id,
                onSelected: _submitting ? null : (_) => _selectOption(opt),
              ),
          ],
        ),
      const SizedBox(height: 16),

      // Lý do tùy chọn
      Text(
        'Lý do chuyển (tùy chọn)',
        style: textTheme.labelLarge?.copyWith(
          fontWeight: FontWeight.w600,
          color: scheme.onSurface,
        ),
      ),
      const SizedBox(height: 6),
      TextField(
        key: const Key('coordinator-reason-input'),
        controller: _reasonCtrl,
        enabled: !_submitting,
        maxLines: 2,
        minLines: 1,
        textInputAction: TextInputAction.done,
        decoration: InputDecoration(
          hintText: kDefaultCoordinatorSwitchReason,
          isDense: true,
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 10,
          ),
        ),
      ),

      // Thông báo lỗi inline (không dùng hộp thoại tự bật)
      AnimatedSize(
        duration: animDur,
        curve: Curves.easeOutCubic,
        alignment: Alignment.topCenter,
        child: _error.isNotEmpty
            ? Container(
                key: const Key('coordinator-switch-error'),
                margin: const EdgeInsets.only(top: 12),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
                decoration: BoxDecoration(
                  color: scheme.errorContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.error_outline_rounded,
                      size: 16,
                      color: scheme.onErrorContainer,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _error,
                        style: textTheme.bodySmall?.copyWith(
                          color: scheme.onErrorContainer,
                        ),
                      ),
                    ),
                  ],
                ),
              )
            : const SizedBox.shrink(),
      ),
      const SizedBox(height: 16),

      // Thanh tóm tắt + nút Chuyển điều phối (chuyển sang trạng thái bận tại chỗ)
      Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHighest.withValues(alpha: 0.4),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: scheme.outlineVariant.withValues(alpha: 0.5),
          ),
        ),
        child: AnimatedSize(
          duration: animDur,
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: AnimatedSwitcher(
            duration: animDur,
            layoutBuilder: (currentChild, previousChildren) => Stack(
              alignment: Alignment.centerLeft,
              children: [
                for (final child in previousChildren)
                  IgnorePointer(child: child),
                ?currentChild,
              ],
            ),
            child: _submitting
                ? Row(
                    key: const Key('coordinator-switch-busy'),
                    children: [
                      const SizedBox(
                        width: 18,
                        height: 18,
                        child: ThrottledSpinner(strokeWidth: 2),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'Đang dừng điều phối viên cũ và chuyển ngữ cảnh…',
                          style: textTheme.bodySmall?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurface,
                          ),
                        ),
                      ),
                    ],
                  )
                : Column(
                    key: const Key('coordinator-switch-idle'),
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        selectedDisplay == null
                            ? 'Chưa chọn model'
                            : [
                                if (cli != null) cli.shortLabel,
                                selectedDisplay.name,
                                if (selectedDisplay.effort != null)
                                  selectedDisplay.effort!,
                              ].join(' · '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'Điều phối viên cũ sẽ dừng. Worker con đang chạy được giữ nguyên.',
                        style: textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        alignment: WrapAlignment.end,
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          OutlinedButton(
                            key: const Key('coordinator-switch-cancel'),
                            onPressed: _submitting
                                ? null
                                : () => Navigator.of(context).maybePop(),
                            child: const Text('Đóng'),
                          ),
                          FilledButton.icon(
                            key: const Key('coordinator-switch-submit'),
                            onPressed: (_submitting || selectedId == null)
                                ? null
                                : _submit,
                            icon: const Icon(
                              Icons.switch_account_rounded,
                              size: 18,
                            ),
                            label: const Text('Chuyển điều phối'),
                          ),
                        ],
                      ),
                    ],
                  ),
          ),
        ),
      ),
    ];
  }
}

class _StepHeader extends StatelessWidget {
  const _StepHeader({required this.step, required this.label});

  final String step;
  final String label;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    return Row(
      children: [
        Container(
          width: 20,
          height: 20,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: scheme.primary.withValues(alpha: 0.16),
            shape: BoxShape.circle,
          ),
          child: Text(
            step,
            style: textTheme.labelSmall?.copyWith(
              fontWeight: FontWeight.w800,
              color: scheme.primary,
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: textTheme.labelLarge?.copyWith(
              fontWeight: FontWeight.w700,
              color: scheme.onSurface,
            ),
          ),
        ),
      ],
    );
  }
}
