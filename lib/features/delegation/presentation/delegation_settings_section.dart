import 'package:muop_agent/core/theme/ai_brand.dart';
import 'package:muop_agent/core/widgets/ai_brand_icon.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/delegation_model_picker.dart';

/// Ngưỡng chiều rộng chuyển sang bố cục tối ưu cho mobile / cột hẹp.
const double _kCompactBreakpoint = 600;

/// Tab **Điều phối model** trong Cài đặt: cấu hình bảng model ưu tiên (priority),
/// độ sâu tối đa (`maxDepth`), số sub-agent tối đa (`maxSubagents`) và fallback tự động.
class DelegationSettingsSection extends StatefulWidget {
  const DelegationSettingsSection({
    super.key,
    required this.serverAddress,
    this.repository = const DelegationRepository(),
  });

  final String serverAddress;
  final DelegationRepository repository;

  @override
  State<DelegationSettingsSection> createState() =>
      _DelegationSettingsSectionState();
}

class _DelegationSettingsSectionState extends State<DelegationSettingsSection> {
  bool _loading = true;
  bool _saving = false;
  String _error = '';
  String _status = '';
  DelegationSettings _draft = const DelegationSettings();
  List<String> _availableModels = const [];
  DelegationModelMeta _meta = const DelegationModelMeta();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant DelegationSettingsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverAddress != widget.serverAddress) {
      _load();
    }
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = '';
    });
    final results = await Future.wait([
      widget.repository.fetchSettings(widget.serverAddress),
      widget.repository.fetchModelMeta(widget.serverAddress),
    ]);
    if (!mounted) return;
    final settings = results[0] as DelegationSettings?;
    final meta = results[1] as DelegationModelMeta;
    final models = meta.models;
    if (settings == null) {
      setState(() {
        _loading = false;
        _error = 'Không tải được cấu hình điều phối từ máy chủ.';
        _availableModels = models;
        _meta = meta;
      });
      return;
    }
    setState(() {
      _loading = false;
      _draft = settings;
      _availableModels = models;
      _meta = meta;
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = '';
      _status = '';
    });
    final err = await widget.repository.saveSettings(
      widget.serverAddress,
      _draft,
    );
    if (!mounted) return;
    if (err != null) {
      setState(() {
        _saving = false;
        _error = err;
      });
      return;
    }
    final refreshed = await widget.repository.fetchSettings(
      widget.serverAddress,
    );
    if (!mounted) return;
    setState(() {
      _saving = false;
      if (refreshed != null) _draft = refreshed;
      _status = 'Đã lưu cấu hình điều phối model.';
    });
  }

  void _addModel(String model) {
    if (_draft.models.any((m) => m.model == model)) return;
    setState(() {
      _status = '';
      _draft = _draft.copyWith(
        models: [
          ..._draft.models,
          DelegationModelRule(model: model),
        ],
      );
    });
  }

  void _reorderModels(int oldIndex, int newIndex) {
    final list = List<DelegationModelRule>.of(_draft.models);
    final item = list.removeAt(oldIndex);
    list.insert(newIndex, item);
    setState(() {
      _status = '';
      _draft = _draft.copyWith(models: list);
    });
  }

  void _updateModelEffort(int index, String newModelId) {
    final oldModel = _draft.models[index].model;
    if (newModelId == oldModel) return;
    final duplicate = _draft.models.asMap().entries.any(
      (e) => e.key != index && e.value.model == newModelId,
    );
    if (duplicate) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
          content: Text(
            'Model với mức suy nghĩ này đã có sẵn trong bảng ưu tiên.',
          ),
        ),
      );
      return;
    }
    final list = List<DelegationModelRule>.of(_draft.models);
    list[index] = list[index].copyWith(model: newModelId);
    // Đồng bộ lại các mục Wave đang trỏ tới model cũ
    final nextComplexity = Map<String, String>.from(_draft.complexityModels);
    nextComplexity.updateAll((_, v) => v == oldModel ? newModelId : v);
    setState(() {
      _status = '';
      _draft = _draft.copyWith(models: list, complexityModels: nextComplexity);
    });
  }

  void _toggleModelComplexity(int index, String tier) {
    final rule = _draft.models[index];
    final next = List<String>.of(rule.complexities);
    if (next.contains(tier)) {
      next.remove(tier);
    } else {
      next.add(tier);
    }
    const order = ['small', 'medium', 'large'];
    next.sort((a, b) => order.indexOf(a).compareTo(order.indexOf(b)));
    final list = List<DelegationModelRule>.of(_draft.models);
    list[index] = rule.copyWith(complexities: next);
    setState(() {
      _status = '';
      _draft = _draft.copyWith(models: list);
    });
  }

  void _updateRule(int index, DelegationModelRule next, {bool rebuild = true}) {
    final list = List<DelegationModelRule>.of(_draft.models);
    list[index] = next;
    if (rebuild) {
      setState(() {
        _status = '';
        _draft = _draft.copyWith(models: list);
      });
    } else {
      _draft = _draft.copyWith(models: list);
    }
  }

  void _removeRule(int index) {
    final list = List<DelegationModelRule>.of(_draft.models)..removeAt(index);
    setState(() {
      _status = '';
      _draft = _draft.copyWith(models: list);
    });
  }

  Future<void> _showAddModelMenu() async {
    final existing = _draft.models.map((m) => m.model).toSet();
    if (_availableModels.every(existing.contains)) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
          content: Text('Tất cả model khả dụng đã có trong bảng ưu tiên.'),
        ),
      );
      return;
    }
    final picked = await showDelegationModelPicker(
      context,
      models: _availableModels,
      labels: _meta.labels,
      effortLevels: _meta.effortLevels,
      existing: existing,
      accountLabels: _meta.accountLabels,
    );
    if (picked != null && mounted) {
      _addModel(picked);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;

    if (_loading) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 24),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              ThrottledSpinner(size: 18, strokeWidth: 2),
              SizedBox(width: 10),
              Flexible(child: Text('Đang tải cấu hình điều phối model…')),
            ],
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < _kCompactBreakpoint;
        final outerH = compact ? 12.0 : 16.0;
        final cardPadding = compact ? 12.0 : 16.0;

        return Column(
          children: [
            Expanded(
              child: ListView(
                padding: EdgeInsets.fromLTRB(outerH, 12, outerH, 20),
                children: [
                  if (_error.isNotEmpty)
                    _Banner(
                      color: scheme.errorContainer,
                      textColor: scheme.onErrorContainer,
                      icon: Icons.error_outline_rounded,
                      text: _error,
                      trailing: TextButton(
                        onPressed: _saving ? null : _load,
                        child: const Text('Thử lại'),
                      ),
                    ),
                  _Card(
                    title: 'PM Mode & Giới hạn điều phối',
                    compact: compact,
                    padding: cardPadding,
                    child: Column(
                      children: [
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          dense: compact,
                          title: const Text('Bật điều phối đa model (PM Mode)'),
                          subtitle: const Text(
                            'Cho phép model chính phân rã công việc và giao cho sub-agent qua MCP muop-agent.',
                          ),
                          value: _draft.enabled,
                          onChanged: _saving
                              ? null
                              : (v) => setState(() {
                                  _status = '';
                                  _draft = _draft.copyWith(enabled: v);
                                }),
                        ),
                        const Divider(height: 20),
                        _StepperRow(
                          compact: compact,
                          label: 'Độ sâu tối đa (maxDepth)',
                          helper: '1 = chỉ PM chính giao việc; 2–4 = sub-agent được phép giao tiếp xuống tầng dưới.',
                          value: _draft.maxDepth,
                          min: 1,
                          max: 4,
                          enabled: !_saving,
                          onChanged: (v) => setState(() {
                            _status = '';
                            _draft = _draft.copyWith(maxDepth: v);
                          }),
                        ),
                        const SizedBox(height: 12),
                        _StepperRow(
                          compact: compact,
                          label: 'Số slot sub-agent (maxSubagents)',
                          helper: 'Số sub-agent được giữ slot cùng lúc trong một cây PM (đang chạy hoặc chờ chạy). Sub-agent xong, lỗi hoặc bị hủy sẽ trả slot; kế hoạch được phép nhiều task hơn số slot.',
                          value: _draft.maxSubagents,
                          min: 1,
                          max: 50,
                          enabled: !_saving,
                          onChanged: (v) => setState(() {
                            _status = '';
                            _draft = _draft.copyWith(maxSubagents: v);
                          }),
                        ),
                        const SizedBox(height: 12),
                        _StepperRow(
                          compact: compact,
                          label: 'Chạy đồng thời tối đa',
                          helper: 'Giới hạn số sub-agent chạy cùng lúc trong một cây conversation (tránh 429).',
                          value: _draft.maxConcurrentTotal,
                          min: 1,
                          max: 10,
                          enabled: !_saving,
                          onChanged: (v) => setState(() {
                            _status = '';
                            _draft = _draft.copyWith(maxConcurrentTotal: v);
                          }),
                        ),
                        const SizedBox(height: 12),
                        _StepperRow(
                          key: const Key('delegation-max-task-retries'),
                          keyPrefix: 'delegation-max-task-retries',
                          compact: compact,
                          label: 'Số lần thử lại task lỗi',
                          helper: 'Số lần model chính được resume (delegate_reply) một task con bị lỗi; quá số này phải thay bằng task mới hoặc bỏ qua (0–10).',
                          value: _draft.maxTaskRetries,
                          min: 0,
                          max: 10,
                          enabled: !_saving,
                          onChanged: (v) => setState(() {
                            _status = '';
                            _draft = _draft.copyWith(maxTaskRetries: v);
                          }),
                        ),
                        const SizedBox(height: 12),
                        _StepperRow(
                          key: const Key('delegation-decision-timeout-mins'),
                          keyPrefix: 'delegation-decision-timeout-mins',
                          compact: compact,
                          label: 'Thời gian chờ quyết định (phút)',
                          helper: 'Thời gian tối đa chờ model chính quyết định khi có task lỗi (1–240 phút).',
                          value: _draft.decisionTimeoutMins,
                          min: 1,
                          max: 240,
                          enabled: !_saving,
                          onChanged: (v) => setState(() {
                            _status = '';
                            _draft = _draft.copyWith(decisionTimeoutMins: v);
                          }),
                        ),
                        const SizedBox(height: 12),
                        _StepperRow(
                          key: const Key('delegation-max-verify-rounds'),
                          keyPrefix: 'delegation-max-verify-rounds',
                          compact: compact,
                          label: 'Số vòng kiểm chứng tối đa',
                          helper: 'Số lần model chính được yêu cầu kiểm chứng và sửa lại trước khi đóng kế hoạch (1–10).',
                          value: _draft.maxVerifyRounds,
                          min: 1,
                          max: 10,
                          enabled: !_saving,
                          onChanged: (v) => setState(() {
                            _status = '';
                            _draft = _draft.copyWith(maxVerifyRounds: v);
                          }),
                        ),
                        const SizedBox(height: 12),
                        _StepperRow(
                          key: const Key('delegation-quota-ceiling'),
                          keyPrefix: 'delegation-quota-ceiling',
                          compact: compact,
                          label: 'Quota 5h còn lại tối thiểu (%)',
                          helper: 'Không giao việc cho model cùng CLI với điều phối viên khi quota 5h còn lại thấp hơn mức này. 0 = tắt.',
                          value: _draft.coordinatorQuotaCeilingPct,
                          min: 0,
                          max: 100,
                          step: 5,
                          valueLabel: (v) => v == 0 ? 'Tắt' : '$v%',
                          enabled: !_saving,
                          onChanged: (v) => setState(() {
                            _status = '';
                            _draft = _draft.copyWith(
                              coordinatorQuotaCeilingPct: v,
                            );
                          }),
                        ),
                        const Divider(height: 20),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          dense: compact,
                          title: const Text(
                            'Tự chuyển model khi lỗi / hết quota',
                          ),
                          subtitle: const Text(
                            'Khi model ưu tiên cao gặp rate-limit hoặc lỗi khởi chạy, tự fallback xuống model kế tiếp.',
                          ),
                          value: _draft.autoFallbackOnError,
                          onChanged: _saving
                              ? null
                              : (v) => setState(() {
                                  _status = '';
                                  _draft = _draft.copyWith(
                                    autoFallbackOnError: v,
                                  );
                                }),
                        ),
                        const Divider(height: 20),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          dense: compact,
                          title: const Text('Tự động duyệt & chạy kế hoạch PM'),
                          subtitle: const Text(
                            'Khi tắt: PM gửi sơ đồ phân rã công việc và chờ bạn bấm "Duyệt & Chạy". Khi bật: tự chạy ngay theo từng wave.',
                          ),
                          value: _draft.autoApprovePlan,
                          onChanged: _saving
                              ? null
                              : (v) => setState(() {
                                  _status = '';
                                  _draft = _draft.copyWith(autoApprovePlan: v);
                                }),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                  _Card(
                    title: compact
                        ? 'Bảng model ưu tiên'
                        : 'Bảng model & thứ tự ưu tiên (Priority)',
                    compact: compact,
                    padding: cardPadding,
                    trailing: OutlinedButton.icon(
                      key: const Key('delegation-add-model-button'),
                      onPressed: _saving ? null : _showAddModelMenu,
                      style: compact
                          ? OutlinedButton.styleFrom(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 6,
                              ),
                              visualDensity: VisualDensity.compact,
                            )
                          : null,
                      icon: const Icon(Icons.add_rounded, size: 17),
                      label: const Text('Thêm model'),
                    ),
                    child: _draft.models.isEmpty
                        ? Padding(
                            padding: const EdgeInsets.symmetric(vertical: 16),
                            child: Text(
                              'Chưa có model nào trong bảng ưu tiên. Bấm "Thêm model" để thêm Claude, agy, Codex hoặc opencode.',
                              style: textTheme.bodyMedium?.copyWith(
                                color: scheme.onSurfaceVariant,
                              ),
                            ),
                          )
                        : ReorderableListView.builder(
                            shrinkWrap: true,
                            physics: const NeverScrollableScrollPhysics(),
                            buildDefaultDragHandles: false,
                            itemCount: _draft.models.length,
                            onReorderItem: _reorderModels,
                            itemBuilder: (context, index) {
                              final rule = _draft.models[index];
                              return _ModelRuleCard(
                                key: ValueKey('delegation-rule-${rule.model}'),
                                index: index,
                                rule: rule,
                                compact: compact,
                                saving: _saving,
                                availableModels: _availableModels,
                                meta: _meta,
                                onEffortChanged: (newId) =>
                                    _updateModelEffort(index, newId),
                                onRoleHintChanged: (v) => _updateRule(
                                  index,
                                  rule.copyWith(roleHint: v),
                                  rebuild: false,
                                ),
                                onMaxConcurrentChanged: (v) => _updateRule(
                                  index,
                                  rule.copyWith(maxConcurrent: v),
                                ),
                                onToggleComplexity: (tier) =>
                                    _toggleModelComplexity(index, tier),
                                onEnabledChanged: (v) => _updateRule(
                                  index,
                                  rule.copyWith(enabled: v),
                                ),
                                onDelete: () => _removeRule(index),
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
            _SaveBar(
              compact: compact,
              saving: _saving,
              status: _status,
              onSave: _save,
            ),
          ],
        );
      },
    );
  }
}

/// Một dòng/thẻ model trong bảng ưu tiên điều phối.
///
/// - Mobile (`compact == true`): bố cục 4 hàng tận dụng toàn bộ chiều rộng thẻ:
///   1. Kéo sắp xếp + `#N` + badge provider | Switch + Xóa
///   2. Tên model đầy đủ (không bị cắt `Ge...`) + nút mức suy nghĩ
///   3. Ô "Vai trò gợi ý" + chọn "Song song" dạng pill gọn
///   4. Hàng 3 nút Wave (`Dễ`, `Vừa`, `Khó`) đều nhau trên một dòng
/// - Desktop (`compact == false`): bố cục ngang nhiều cột gọn gàng.
class _ModelRuleCard extends StatelessWidget {
  const _ModelRuleCard({
    super.key,
    required this.index,
    required this.rule,
    required this.compact,
    required this.saving,
    required this.availableModels,
    required this.meta,
    required this.onEffortChanged,
    required this.onRoleHintChanged,
    required this.onMaxConcurrentChanged,
    required this.onToggleComplexity,
    required this.onEnabledChanged,
    required this.onDelete,
  });

  final int index;
  final DelegationModelRule rule;
  final bool compact;
  final bool saving;
  final List<String> availableModels;
  final DelegationModelMeta meta;
  final ValueChanged<String> onEffortChanged;
  final ValueChanged<String> onRoleHintChanged;
  final ValueChanged<int> onMaxConcurrentChanged;
  final ValueChanged<String> onToggleComplexity;
  final ValueChanged<bool> onEnabledChanged;
  final VoidCallback onDelete;

  Widget _buildProviderBadge(BuildContext context) {
    if (isOpencodeModelId(rule.model)) {
      return ProviderBrandBadge(
        providerKey: kOpencodeProvider,
        label: rule.providerLabel,
      );
    }
    return AiBrandBadge(
      brand:
          AiBrand.ofModel(rule.model) ??
          AiBrand.ofProviderKey(rule.providerLabel),
      label: rule.providerLabel,
    );
  }

  Widget _buildEffortControl(BuildContext context) {
    final scheme = context.scheme;
    final brandColor = isOpencodeModelId(rule.model)
        ? opencodeBrandColor(context)
        : (AiBrand.ofModel(rule.model) ??
                  AiBrand.ofProviderKey(rule.providerLabel))
              ?.color ??
          scheme.primary;
    final textTheme = Theme.of(context).textTheme;
    final effortOpts = effortOptionsForModel(
      rule.model,
      availableModels: availableModels,
      labels: meta.labels,
      effortLevels: meta.effortLevels,
    );
    final curDisplay = modelDisplayOf(
      rule.model,
      labels: meta.labels,
      effortLevels: meta.effortLevels,
      accountLabels: meta.accountLabels,
    );
    if (effortOpts.length > 1) {
      return PopupMenuButton<String>(
        key: ValueKey('delegation-effort-${rule.model}'),
        tooltip: 'Đổi mức suy nghĩ',
        enabled: !saving,
        onSelected: onEffortChanged,
        itemBuilder: (_) => [
          for (final opt in effortOpts)
            PopupMenuItem<String>(
              value: opt.id,
              child: Row(
                children: [
                  Icon(
                    opt.id == rule.model
                        ? Icons.check_rounded
                        : Icons.psychology_alt_outlined,
                    size: 16,
                    color: opt.id == rule.model
                        ? brandColor
                        : scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    opt.effort == null
                        ? 'Mặc định'
                        : ModelGroup.effortLabel(opt.effort!),
                  ),
                ],
              ),
            ),
        ],
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 9 : 7,
            vertical: compact ? 4 : 3,
          ),
          decoration: BoxDecoration(
            color: brandColor.withValues(alpha: 0.12),
            border: Border.all(
              color: brandColor.withValues(alpha: 0.45),
              width: 0.9,
            ),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                curDisplay.effort ?? 'Mặc định',
                style: textTheme.labelSmall?.copyWith(
                  color: brandColor,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(width: 2),
              Icon(
                Icons.arrow_drop_down_rounded,
                size: 16,
                color: brandColor,
              ),
            ],
          ),
        ),
      );
    }
    if (curDisplay.effort case final effort?) {
      return Container(
        key: ValueKey('delegation-effort-${rule.model}'),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          border: Border.all(color: scheme.outlineVariant),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(effort, style: textTheme.labelSmall),
      );
    }
    return const SizedBox.shrink();
  }

  Widget _buildRoleHintField(BuildContext context) {
    final scheme = context.scheme;
    return TextFormField(
      key: ValueKey('role-hint-${rule.model}'),
      initialValue: rule.roleHint,
      enabled: !saving,
      style: Theme.of(context).textTheme.bodyMedium,
      decoration: InputDecoration(
        isDense: true,
        labelText: 'Vai trò gợi ý',
        hintText: 'backend, ui...',
        filled: true,
        fillColor: scheme.surfaceContainer.withValues(alpha: 0.65),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 10,
          vertical: 10,
        ),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: 0.65),
          ),
        ),
      ),
      onChanged: onRoleHintChanged,
    );
  }

  Widget _buildConcurrencyPicker(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    return Container(
      height: 42,
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainer.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: scheme.outlineVariant.withValues(alpha: 0.65),
        ),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<int>(
          value: rule.maxConcurrent.clamp(1, 5),
          isDense: true,
          borderRadius: BorderRadius.circular(10),
          style: textTheme.bodySmall?.copyWith(
            color: scheme.onSurface,
            fontWeight: FontWeight.w600,
          ),
          onChanged: saving
              ? null
              : (v) {
                  if (v != null) onMaxConcurrentChanged(v);
                },
          items: [
            for (var n = 1; n <= 5; n++)
              DropdownMenuItem(value: n, child: Text('Song song: $n')),
          ],
        ),
      ),
    );
  }

  Widget _buildWaveSelector(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    const tiers = [
      ('small', 'Dễ', 'Dễ (small)'),
      ('medium', 'Vừa', 'Vừa (medium)'),
      ('large', 'Khó', 'Khó (large)'),
    ];

    if (compact) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Wave đảm nhận',
            style: textTheme.labelSmall?.copyWith(
              color: scheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              for (var i = 0; i < tiers.length; i++) ...[
                if (i > 0) const SizedBox(width: 6),
                Expanded(
                  child: Tooltip(
                    message: tiers[i].$3,
                    child: SizedBox(
                      width: double.infinity,
                      child: FilterChip(
                        key: ValueKey(
                          'delegation-wave-${rule.model}-${tiers[i].$1}',
                        ),
                        label: Center(
                          child: Text(
                            tiers[i].$2,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.labelSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        labelPadding: const EdgeInsets.symmetric(horizontal: 2),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 4,
                        ),
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        selected: rule.complexities.contains(tiers[i].$1),
                        onSelected: saving
                            ? null
                            : (_) => onToggleComplexity(tiers[i].$1),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ],
      );
    }

    return Wrap(
      spacing: 6,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          'Wave:',
          style: textTheme.labelSmall?.copyWith(
            color: scheme.onSurfaceVariant,
            fontWeight: FontWeight.w600,
          ),
        ),
        for (final tier in tiers)
          FilterChip(
            key: ValueKey('delegation-wave-${rule.model}-${tier.$1}'),
            label: Text(tier.$3, style: textTheme.labelSmall),
            visualDensity: VisualDensity.compact,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            selected: rule.complexities.contains(tier.$1),
            onSelected: saving ? null : (_) => onToggleComplexity(tier.$1),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final highContrast = MediaQuery.highContrastOf(context);
    final duration = reduceMotionOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 180);
    final display = modelDisplayOf(
      rule.model,
      labels: meta.labels,
      effortLevels: meta.effortLevels,
      accountLabels: meta.accountLabels,
    );
    final brandColor = isOpencodeModelId(rule.model)
        ? opencodeBrandColor(context)
        : (AiBrand.ofModel(rule.model) ??
                  AiBrand.ofProviderKey(rule.providerLabel))
              ?.color;

    final decoration = BoxDecoration(
      color: highContrast
          ? scheme.surfaceContainerHighest
          : scheme.surfaceContainerHighest.withValues(alpha: 0.42),
      borderRadius: BorderRadius.circular(14),
      border: Border.all(
        color: scheme.outlineVariant.withValues(
          alpha: highContrast ? 0.9 : 0.45,
        ),
        width: 0.85,
      ),
    );

    if (compact) {
      return Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.fromLTRB(10, 8, 8, 12),
        decoration: decoration,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Hàng 1: tay cầm kéo + #N + provider | bật/tắt + xóa
            Row(
              children: [
                ReorderableDragStartListener(
                  index: index,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 2,
                      vertical: 4,
                    ),
                    child: Icon(
                      Icons.drag_indicator_rounded,
                      size: 20,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Text(
                  '#${index + 1}',
                  style: textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w800,
                    color: scheme.primary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: _buildProviderBadge(context),
                  ),
                ),
                Switch(
                  value: rule.enabled,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  onChanged: saving ? null : onEnabledChanged,
                ),
                IconButton(
                  tooltip: 'Xóa khỏi bảng ưu tiên',
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(
                    width: 36,
                    height: 36,
                  ),
                  padding: EdgeInsets.zero,
                  onPressed: saving ? null : onDelete,
                  icon: Icon(
                    Icons.delete_outline_rounded,
                    size: 20,
                    color: scheme.error,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            AnimatedOpacity(
              duration: duration,
              opacity: rule.enabled ? 1.0 : 0.55,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Hàng 2: tên model đầy đủ + mức suy nghĩ
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          child: Text(
                            display.name,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w700,
                              height: 1.25,
                              color: brandColor,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        _buildEffortControl(context),
                      ],
                    ),
                    const SizedBox(height: 12),
                    // Hàng 3: vai trò gợi ý + song song
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(child: _buildRoleHintField(context)),
                        const SizedBox(width: 8),
                        _buildConcurrencyPicker(context),
                      ],
                    ),
                    const SizedBox(height: 10),
                    // Hàng 4: 3 nút Wave trên một dòng
                    _buildWaveSelector(context),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
    }

    // Bố cục Desktop rộng rãi
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: decoration,
      child: Row(
        children: [
          ReorderableDragStartListener(
            index: index,
            child: Icon(
              Icons.drag_indicator_rounded,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 6),
          Text(
            '#${index + 1}',
            style: textTheme.labelLarge?.copyWith(
              fontWeight: FontWeight.w700,
              color: scheme.primary,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: AnimatedOpacity(
              duration: duration,
              opacity: rule.enabled ? 1.0 : 0.55,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      _buildProviderBadge(context),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          display.name,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: brandColor,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      _buildEffortControl(context),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      SizedBox(width: 180, child: _buildRoleHintField(context)),
                      _buildConcurrencyPicker(context),
                    ],
                  ),
                  const SizedBox(height: 8),
                  _buildWaveSelector(context),
                ],
              ),
            ),
          ),
          const SizedBox(width: 8),
          Switch(
            value: rule.enabled,
            onChanged: saving ? null : onEnabledChanged,
          ),
          IconButton(
            tooltip: 'Xóa khỏi bảng ưu tiên',
            onPressed: saving ? null : onDelete,
            icon: Icon(Icons.delete_outline_rounded, color: scheme.error),
          ),
        ],
      ),
    );
  }
}

class _SaveBar extends StatelessWidget {
  const _SaveBar({
    required this.compact,
    required this.saving,
    required this.status,
    required this.onSave,
  });

  final bool compact;
  final bool saving;
  final String status;
  final VoidCallback onSave;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final button = FilledButton.icon(
      key: const Key('delegation-save-button'),
      onPressed: saving ? null : onSave,
      style: compact
          ? FilledButton.styleFrom(minimumSize: const Size(double.infinity, 44))
          : null,
      icon: saving
          ? const SizedBox(
              width: 16,
              height: 16,
              child: ThrottledSpinner(strokeWidth: 2),
            )
          : const Icon(Icons.save_rounded, size: 18),
      label: Text(saving ? 'Đang lưu…' : 'Lưu cấu hình'),
    );

    return Container(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        border: Border(
          top: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: 0.45),
            width: 0.85,
          ),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            compact ? 12 : 16,
            10,
            compact ? 12 : 16,
            12,
          ),
          child: compact
              ? Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (status.isNotEmpty) ...[
                      Row(
                        children: [
                          Icon(
                            Icons.check_circle_outline_rounded,
                            size: 16,
                            color: context.status.success,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              status,
                              style: textTheme.bodySmall?.copyWith(
                                color: scheme.primary,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                    ],
                    button,
                  ],
                )
              : Row(
                  children: [
                    Expanded(
                      child: status.isNotEmpty
                          ? Text(
                              status,
                              style: textTheme.bodyMedium?.copyWith(
                                color: scheme.primary,
                                fontWeight: FontWeight.w600,
                              ),
                            )
                          : const SizedBox.shrink(),
                    ),
                    const SizedBox(width: 12),
                    button,
                  ],
                ),
        ),
      ),
    );
  }
}

class _Card extends StatelessWidget {
  const _Card({
    required this.title,
    required this.child,
    this.trailing,
    this.compact = false,
    this.padding = 16,
  });

  final String title;
  final Widget child;
  final Widget? trailing;
  final bool compact;
  final double padding;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    return Material(
      color: scheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.4)),
      ),
      child: Padding(
        padding: EdgeInsets.all(padding),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    style:
                        (compact ? textTheme.titleSmall : textTheme.titleMedium)
                            ?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
                if (trailing != null) ...[const SizedBox(width: 8), trailing!],
              ],
            ),
            const SizedBox(height: 12),
            child,
          ],
        ),
      ),
    );
  }
}

class _StepperRow extends StatelessWidget {
  const _StepperRow({
    super.key,
    this.keyPrefix,
    this.compact = false,
    required this.label,
    required this.helper,
    required this.value,
    required this.min,
    required this.max,
    required this.enabled,
    required this.onChanged,
    this.step = 1,
    this.valueLabel,
  });

  final String? keyPrefix;
  final bool compact;
  final String label;
  final String helper;
  final int value;
  final int min;
  final int max;
  final bool enabled;
  final ValueChanged<int> onChanged;

  /// Bước tăng/giảm (mặc định 1).
  final int step;

  /// Nhãn hiển thị giá trị (mặc định là số thường).
  final String Function(int value)? valueLabel;

  Widget _buildStepper(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final scheme = context.scheme;
    final prefix = keyPrefix;
    final decBtn = IconButton.outlined(
      key: prefix == null ? null : Key('$prefix-dec'),
      visualDensity: compact ? VisualDensity.compact : VisualDensity.standard,
      constraints: compact
          ? const BoxConstraints.tightFor(width: 34, height: 34)
          : null,
      padding: compact ? EdgeInsets.zero : null,
      onPressed: enabled && value > min
          ? () => onChanged((value - step).clamp(min, max))
          : null,
      icon: Icon(Icons.remove_rounded, size: compact ? 16 : 18),
    );
    final incBtn = IconButton.outlined(
      key: prefix == null ? null : Key('$prefix-inc'),
      visualDensity: compact ? VisualDensity.compact : VisualDensity.standard,
      constraints: compact
          ? const BoxConstraints.tightFor(width: 34, height: 34)
          : null,
      padding: compact ? EdgeInsets.zero : null,
      onPressed: enabled && value < max
          ? () => onChanged((value + step).clamp(min, max))
          : null,
      icon: Icon(Icons.add_rounded, size: compact ? 16 : 18),
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        decBtn,
        ConstrainedBox(
          constraints: BoxConstraints(minWidth: compact ? 38 : 40),
          child: Text(
            valueLabel?.call(value) ?? '$value',
            key: prefix == null ? null : Key('$prefix-value'),
            textAlign: TextAlign.center,
            style: (compact ? textTheme.titleSmall : textTheme.titleMedium)
                ?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: scheme.onSurface,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
          ),
        ),
        incBtn,
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final scheme = context.scheme;

    if (compact) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _buildStepper(context),
            ],
          ),
          const SizedBox(height: 3),
          Text(
            helper,
            style: textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
              height: 1.35,
            ),
          ),
        ],
      );
    }

    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                helper,
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 12),
        _buildStepper(context),
      ],
    );
  }
}

class _Banner extends StatelessWidget {
  const _Banner({
    required this.color,
    required this.textColor,
    required this.icon,
    required this.text,
    this.trailing,
  });

  final Color color;
  final Color textColor;
  final IconData icon;
  final String text;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(icon, size: 18, color: textColor),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: textColor),
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}
