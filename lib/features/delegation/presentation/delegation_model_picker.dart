import 'package:muop_agent/core/theme/ai_brand.dart';
import 'package:muop_agent/core/widgets/ai_brand_icon.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/delegation/domain/account_model.dart';

/// Tên hiển thị của một model trong bảng điều phối: nhóm model (ví dụ "Gemini Hydrogen") và mức suy nghĩ
/// (ví dụ "High"). Không hiện id kỹ thuật như `agy:gemini-4-hydrogen-high`.
({String name, String? effort}) modelDisplayOf(
  String model, {
  required Map<String, String> labels,
  required List<String> effortLevels,
  Map<String, String> accountLabels = const {},
}) {
  final levels = resolveEffortLevels(effortLevels);
  // Model của tài khoản sandbox (agy, Claude, Codex): tên theo model gốc, thêm nhãn tài khoản
  // (ví dụ "Gemini 4 Neon · Dev", "Claude Sonnet 5.5 · Dev")
  final split = splitSandboxModel(model);
  final group = groupModels([split.base], labels, effortLevels: levels).first;
  final effort = parseModelId(split.base, levels: levels).effort;
  final account = split.account;
  return (
    name: account == null
        ? group.label
        : '${group.label} · ${accountDisplayLabel(account, accountLabels)}',
    effort: effort == null ? null : ModelGroup.effortLabel(effort),
  );
}

/// Tìm tất cả lựa chọn mức suy nghĩ cùng nhóm model với [model] trong danh sách khả dụng.
List<ModelOption> effortOptionsForModel(
  String model, {
  required List<String> availableModels,
  required Map<String, String> labels,
  required List<String> effortLevels,
}) {
  final levels = resolveEffortLevels(effortLevels);
  final merged = <String>{model, ...availableModels};
  final groups = groupModelsWithAccounts(merged, labels, effortLevels: levels);
  // Tìm nhóm chứa chính model này: tách theo tài khoản nên chỉ so id nhóm gốc là chưa đủ
  for (final g in groups) {
    if (g.options.any((o) => o.id == model)) {
      return g.options;
    }
  }
  return const [];
}

/// Mở sheet chọn model thêm vào bảng ưu tiên theo 3 bước:
/// **1. Chọn CLI [Agy / Claude / Codex / opencode] → 2. Chọn Model → 3. Chọn Mức suy nghĩ**.
/// Trả về id model đã chọn (kèm mức), hoặc `null` nếu đóng.
Future<String?> showDelegationModelPicker(
  BuildContext context, {
  required List<String> models,
  required Map<String, String> labels,
  required List<String> effortLevels,
  required Set<String> existing,
  Map<String, String> accountLabels = const {},
}) {
  return showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (ctx) => SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(ctx).height * 0.82,
        ),
        child: DelegationModelPickerSheet(
          models: models,
          labels: labels,
          effortLevels: effortLevels,
          existing: existing,
          accountLabels: accountLabels,
        ),
      ),
    ),
  );
}

enum _CliProvider {
  agy('agy:', 'Agy', 'Antigravity (agy)'),
  claude('claude-cli:', 'Claude', 'Claude (CLI)'),
  codex('codex:', 'Codex', 'OpenAI Codex'),
  opencode(kOpencodeModelPrefix, 'opencode', 'opencode');

  const _CliProvider(this.prefix, this.shortLabel, this.fullLabel);
  final String prefix;
  final String shortLabel;
  final String fullLabel;

  AiBrand? get brand => switch (this) {
    agy => AiBrand.antigravity,
    claude => AiBrand.claude,
    codex => AiBrand.codex,
    opencode => null,
  };
}

/// Sheet 3 bước gọn gàng: chọn CLI → chọn model → chọn mức suy nghĩ → bấm **Thêm model**.
class DelegationModelPickerSheet extends StatefulWidget {
  const DelegationModelPickerSheet({
    super.key,
    required this.models,
    required this.labels,
    required this.effortLevels,
    required this.existing,
    this.accountLabels = const {},
  });

  final List<String> models;
  final Map<String, String> labels;
  final List<String> effortLevels;
  final Set<String> existing;

  /// Nhãn tài khoản sandbox (agy, Claude, Codex) theo mã; model của tài khoản đó hiện trong nhóm CLI của nó kèm nhãn (`· Dev`)
  final Map<String, String> accountLabels;

  @override
  State<DelegationModelPickerSheet> createState() =>
      _DelegationModelPickerSheetState();
}

class _DelegationModelPickerSheetState
    extends State<DelegationModelPickerSheet> {
  late final List<String> _levels;
  late final Map<_CliProvider, List<ModelGroup>> _groupsByCli;
  _CliProvider? _selectedCli;
  String? _selectedGroupId;
  String? _selectedOptionId;

  @override
  void initState() {
    super.initState();
    _levels = resolveEffortLevels(widget.effortLevels);
    _groupsByCli = {
      for (final p in _CliProvider.values)
        p: p == _CliProvider.opencode
            ? sortModelGroupsForSelection(
                groupModelsWithAccounts(
                  widget.models.where(isOpencodeModelId),
                  widget.labels,
                  effortLevels: _levels,
                  accountLabels: widget.accountLabels,
                ),
              )
            : groupModelsWithAccounts(
                widget.models.where((m) => m.startsWith(p.prefix)),
                widget.labels,
                effortLevels: _levels,
                accountLabels: widget.accountLabels,
              ),
    };
    for (final p in _CliProvider.values) {
      if (_groupsByCli[p]!.isNotEmpty) {
        _selectCli(p, notify: false);
        break;
      }
    }
  }

  void _selectCli(_CliProvider cli, {bool notify = true}) {
    final groups = _groupsByCli[cli] ?? const [];
    final firstGroup = groups.isNotEmpty ? groups.first : null;
    final defaultOpt = firstGroup != null
        ? _pickDefaultOption(firstGroup)
        : null;
    void apply() {
      _selectedCli = cli;
      _selectedGroupId = firstGroup?.id;
      _selectedOptionId = defaultOpt?.id;
    }

    if (notify) {
      setState(apply);
    } else {
      apply();
    }
  }

  void _selectGroup(ModelGroup group) {
    final defaultOpt = _pickDefaultOption(group);
    setState(() {
      _selectedGroupId = group.id;
      _selectedOptionId = defaultOpt.id;
    });
  }

  ModelOption _pickDefaultOption(ModelGroup group) {
    // Ưu tiên chọn mức chưa được thêm; fallback mức medium hoặc option đầu tiên
    final preferred = group.preferredOption();
    if (!widget.existing.contains(preferred.id)) return preferred;
    for (final opt in group.options) {
      if (!widget.existing.contains(opt.id)) return opt;
    }
    return preferred;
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

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final availableClis = _CliProvider.values
        .where((p) => (_groupsByCli[p] ?? const []).isNotEmpty)
        .toList();

    if (availableClis.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(24),
        child: Text(
          'Chưa có model nào. Kiểm tra Claude CLI, tài khoản agy, Codex hoặc opencode đã sẵn sàng.',
          style: textTheme.bodyMedium,
        ),
      );
    }

    final cli = _selectedCli ?? availableClis.first;
    final groups = _groupsByCli[cli] ?? const [];
    final group = _currentGroup;
    final selectedId = _selectedOptionId;
    final selectedAlreadyAdded =
        selectedId != null && widget.existing.contains(selectedId);
    final selectedDisplay = selectedId == null
        ? null
        : modelDisplayOf(
            selectedId,
            labels: widget.labels,
            effortLevels: _levels,
            accountLabels: widget.accountLabels,
          );

    final cliColor = cli.brand?.color ?? opencodeBrandColor(context);
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'Thêm model điều phối',
            style: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 16),

          // Bước 1: Chọn CLI (Agy / Claude / Codex / opencode)
          _StepLabel(step: '1', label: 'Chọn CLI'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final p in _CliProvider.values)
                () {
                  final count = (_groupsByCli[p] ?? const []).length;
                  final enabled = count > 0;
                  final selected = cli == p;
                  final color = p.brand?.color ?? opencodeBrandColor(context);
                  return ChoiceChip(
                    key: ValueKey('picker-cli-${p.name}'),
                    avatar: ProviderBrandIcon(
                      providerKey: p.name,
                      size: 15,
                      color: color,
                    ),
                    label: Text(
                      '${p.shortLabel} ($count)',
                      style: TextStyle(
                        color: color,
                        fontWeight: selected ? FontWeight.w800 : null,
                      ),
                    ),
                    selectedColor: color.withValues(alpha: 0.18),
                    side: BorderSide(
                      color: color.withValues(alpha: selected ? 0.7 : 0.3),
                    ),
                    selected: selected,
                    onSelected: enabled ? (_) => _selectCli(p) : null,
                  );
                }(),
            ],
          ),
          const SizedBox(height: 18),

          // Bước 2: Chọn Model thuộc CLI đã chọn
          _StepLabel(step: '2', label: 'Chọn Model (${cli.fullLabel})'),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(
            key: ValueKey('picker-model-dropdown-${cli.name}'),
            initialValue: group?.id,
            isExpanded: true,
            decoration: InputDecoration(
              isDense: true,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
              ),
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
                    cli == _CliProvider.opencode
                        ? '${opencodeProviderLabel(opencodeProviderIdOf(g.id))} · ${g.label}'
                        : g.label,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: (gid) {
              if (gid == null) return;
              for (final g in groups) {
                if (g.id == gid) {
                  _selectGroup(g);
                  break;
                }
              }
            },
          ),
          const SizedBox(height: 18),

          // Bước 3: Chọn Mức suy nghĩ
          _StepLabel(step: '3', label: 'Chọn mức suy nghĩ'),
          const SizedBox(height: 8),
          if (group != null)
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final opt in group.options)
                  () {
                    final added = widget.existing.contains(opt.id);
                    final isSelected = selectedId == opt.id;
                    final label = opt.effort == null
                        ? 'Mặc định'
                        : ModelGroup.effortLabel(opt.effort!);
                    return ChoiceChip(
                      key: ValueKey('picker-option-${opt.id}'),
                      selectedColor: cliColor.withValues(alpha: 0.18),
                      side: BorderSide(
                        color: cliColor.withValues(
                          alpha: isSelected ? 0.7 : 0.3,
                        ),
                      ),
                      label: Text(
                        added ? '$label · đã thêm' : label,
                        style: TextStyle(color: cliColor),
                      ),
                      avatar: added
                          ? const Icon(Icons.check_rounded, size: 15)
                          : null,
                      selected: isSelected && !added,
                      onSelected: added
                          ? null
                          : (_) => setState(() => _selectedOptionId = opt.id),
                    );
                  }(),
              ],
            ),
          const SizedBox(height: 20),

          // Xác nhận thêm model
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest.withValues(alpha: 0.4),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: scheme.outlineVariant.withValues(alpha: 0.5),
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        selectedDisplay == null
                            ? 'Chưa chọn model'
                            : '${cli.shortLabel} · ${selectedDisplay.name}',
                        style: textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        selectedAlreadyAdded
                            ? 'Mức suy nghĩ này đã có trong bảng ưu tiên'
                            : (selectedDisplay?.effort != null
                                  ? 'Mức suy nghĩ: ${selectedDisplay!.effort}'
                                  : 'Mức suy nghĩ: Mặc định'),
                        style: textTheme.bodySmall?.copyWith(
                          color: selectedAlreadyAdded
                              ? scheme.error
                              : scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                FilledButton.icon(
                  key: const ValueKey('picker-confirm-btn'),
                  onPressed: (selectedId == null || selectedAlreadyAdded)
                      ? null
                      : () => Navigator.of(context).pop(selectedId),
                  icon: const Icon(Icons.add_rounded, size: 18),
                  label: const Text('Thêm'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _StepLabel extends StatelessWidget {
  const _StepLabel({required this.step, required this.label});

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
            maxLines: 2,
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
