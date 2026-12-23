import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';
import 'package:muop_agent/features/delegation/presentation/delegation_model_picker.dart';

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
    final duplicate = _draft.models
        .asMap()
        .entries
        .any((e) => e.key != index && e.value.model == newModelId);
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
      _draft = _draft.copyWith(
        models: list,
        complexityModels: nextComplexity,
      );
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
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            ThrottledSpinner(size: 18, strokeWidth: 2),
            SizedBox(width: 10),
            Flexible(child: Text('Đang tải cấu hình điều phối model…')),
          ],
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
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
          child: Column(
            children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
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
                label: 'Trần quota 5h (%)',
                helper: 'Khi quota 5h của CLI cùng loại với model điều phối đã dùng ≥ mức này, không giao việc cho model cùng CLI. Đặt 0 để tắt.',
                value: _draft.coordinatorQuotaCeilingPct,
                min: 0,
                max: 100,
                step: 5,
                valueLabel: (v) => v == 0 ? 'Tắt' : '$v%',
                enabled: !_saving,
                onChanged: (v) => setState(() {
                  _status = '';
                  _draft = _draft.copyWith(coordinatorQuotaCeilingPct: v);
                }),
              ),
              const Divider(height: 20),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Tự chuyển model khi lỗi / hết quota'),
                subtitle: const Text(
                  'Khi model ưu tiên cao gặp rate-limit hoặc lỗi khởi chạy, tự fallback xuống model kế tiếp.',
                ),
                value: _draft.autoFallbackOnError,
                onChanged: _saving
                    ? null
                    : (v) => setState(() {
                        _status = '';
                        _draft = _draft.copyWith(autoFallbackOnError: v);
                      }),
              ),
              const Divider(height: 20),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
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
        const SizedBox(height: 16),
        _Card(
          title: 'Bảng model & thứ tự ưu tiên (Priority)',
          trailing: OutlinedButton.icon(
            onPressed: _saving ? null : _showAddModelMenu,
            icon: const Icon(Icons.add_rounded, size: 18),
            label: const Text('Thêm model'),
          ),
          child: _draft.models.isEmpty
              ? Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  child: Text(
                    'Chưa có model nào trong bảng ưu tiên. Bấm "Thêm model" để thêm cả Claude và agy.',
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
                    return Container(
                      key: ValueKey('delegation-rule-${rule.model}'),
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHighest.withValues(
                          alpha: 0.45,
                        ),
                        borderRadius: BorderRadius.circular(12),
                      ),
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
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: rule.providerLabel == 'Claude'
                                            ? scheme.tertiaryContainer
                                            : scheme.secondaryContainer,
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Text(
                                        rule.providerLabel,
                                        style: textTheme.labelSmall?.copyWith(
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Expanded(
                                      child: Text(
                                        modelDisplayOf(
                                          rule.model,
                                          labels: _meta.labels,
                                          effortLevels: _meta.effortLevels,
                                        ).name,
                                        overflow: TextOverflow.ellipsis,
                                        style: textTheme.bodyMedium?.copyWith(
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                    () {
                                      final effortOpts = effortOptionsForModel(
                                        rule.model,
                                        availableModels: _availableModels,
                                        labels: _meta.labels,
                                        effortLevels: _meta.effortLevels,
                                      );
                                      final curDisplay = modelDisplayOf(
                                        rule.model,
                                        labels: _meta.labels,
                                        effortLevels: _meta.effortLevels,
                                      );
                                      if (effortOpts.length > 1) {
                                        return Padding(
                                          padding: const EdgeInsets.only(
                                            left: 6,
                                          ),
                                          child: PopupMenuButton<String>(
                                            key: ValueKey(
                                              'delegation-effort-${rule.model}',
                                            ),
                                            tooltip: 'Đổi mức suy nghĩ',
                                            enabled: !_saving,
                                            onSelected: (newId) =>
                                                _updateModelEffort(
                                                  index,
                                                  newId,
                                                ),
                                            itemBuilder: (_) => [
                                              for (final opt in effortOpts)
                                                PopupMenuItem<String>(
                                                  value: opt.id,
                                                  child: Row(
                                                    children: [
                                                      Icon(
                                                        opt.id == rule.model
                                                            ? Icons
                                                                  .check_rounded
                                                            : Icons
                                                                  .psychology_alt_outlined,
                                                        size: 16,
                                                        color:
                                                            opt.id == rule.model
                                                            ? scheme.primary
                                                            : scheme
                                                                  .onSurfaceVariant,
                                                      ),
                                                      const SizedBox(width: 8),
                                                      Text(
                                                        opt.effort == null
                                                            ? 'Mặc định'
                                                            : ModelGroup.effortLabel(
                                                                opt.effort!,
                                                              ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                            ],
                                            child: Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 6,
                                                    vertical: 2,
                                                  ),
                                              decoration: BoxDecoration(
                                                border: Border.all(
                                                  color: scheme.primary
                                                      .withValues(alpha: 0.45),
                                                ),
                                                borderRadius:
                                                    BorderRadius.circular(6),
                                              ),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Text(
                                                    curDisplay.effort ??
                                                        'Mặc định',
                                                    style: textTheme.labelSmall
                                                        ?.copyWith(
                                                          color: scheme.primary,
                                                          fontWeight:
                                                              FontWeight.w600,
                                                        ),
                                                  ),
                                                  const SizedBox(width: 2),
                                                  Icon(
                                                    Icons
                                                        .arrow_drop_down_rounded,
                                                    size: 14,
                                                    color: scheme.primary,
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        );
                                      }
                                      if (curDisplay.effort
                                          case final effort?) {
                                        return Padding(
                                          padding: const EdgeInsets.only(
                                            left: 6,
                                          ),
                                          child: Container(
                                            key: ValueKey(
                                              'delegation-effort-${rule.model}',
                                            ),
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6,
                                              vertical: 2,
                                            ),
                                            decoration: BoxDecoration(
                                              border: Border.all(
                                                color: scheme.outlineVariant,
                                              ),
                                              borderRadius:
                                                  BorderRadius.circular(6),
                                            ),
                                            child: Text(
                                              effort,
                                              style: textTheme.labelSmall,
                                            ),
                                          ),
                                        );
                                      }
                                      return const SizedBox.shrink();
                                    }(),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 6,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    SizedBox(
                                      width: 150,
                                      child: TextFormField(
                                        key: ValueKey(
                                          'role-hint-${rule.model}',
                                        ),
                                        initialValue: rule.roleHint,
                                        enabled: !_saving,
                                        decoration: const InputDecoration(
                                          isDense: true,
                                          labelText: 'Vai trò gợi ý',
                                          hintText: 'backend, ui...',
                                          border: OutlineInputBorder(),
                                        ),
                                        onChanged: (v) {
                                          final list =
                                              List<DelegationModelRule>.of(
                                                _draft.models,
                                              );
                                          list[index] = rule.copyWith(
                                            roleHint: v,
                                          );
                                          _draft = _draft.copyWith(
                                            models: list,
                                          );
                                        },
                                      ),
                                    ),
                                    DropdownButton<int>(
                                      value: rule.maxConcurrent.clamp(1, 10),
                                      onChanged: _saving
                                          ? null
                                          : (v) {
                                              if (v == null) return;
                                              final list =
                                                  List<DelegationModelRule>.of(
                                                    _draft.models,
                                                  );
                                              list[index] = rule.copyWith(
                                                maxConcurrent: v,
                                              );
                                              setState(
                                                () => _draft = _draft.copyWith(
                                                  models: list,
                                                ),
                                              );
                                            },
                                      items: [
                                        for (var n = 1; n <= 5; n++)
                                          DropdownMenuItem(
                                            value: n,
                                            child: Text('Song song: $n'),
                                          ),
                                      ],
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                Wrap(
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
                                    for (final tier in const [
                                      ('small', 'Dễ (small)'),
                                      ('medium', 'Vừa (medium)'),
                                      ('large', 'Khó (large)'),
                                    ])
                                      FilterChip(
                                        key: ValueKey(
                                          'delegation-wave-${rule.model}-${tier.$1}',
                                        ),
                                        label: Text(
                                          tier.$2,
                                          style: textTheme.labelSmall,
                                        ),
                                        visualDensity: VisualDensity.compact,
                                        materialTapTargetSize:
                                            MaterialTapTargetSize.shrinkWrap,
                                        selected: rule.complexities.contains(
                                          tier.$1,
                                        ),
                                        onSelected: _saving
                                            ? null
                                            : (_) => _toggleModelComplexity(
                                                index,
                                                tier.$1,
                                              ),
                                      ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                          Switch(
                            value: rule.enabled,
                            onChanged: _saving
                                ? null
                                : (v) {
                                    final list = List<DelegationModelRule>.of(
                                      _draft.models,
                                    );
                                    list[index] = rule.copyWith(enabled: v);
                                    setState(
                                      () => _draft = _draft.copyWith(
                                        models: list,
                                      ),
                                    );
                                  },
                          ),
                          IconButton(
                            tooltip: 'Xóa khỏi bảng ưu tiên',
                            onPressed: _saving
                                ? null
                                : () {
                                    final list = List<DelegationModelRule>.of(
                                      _draft.models,
                                    )..removeAt(index);
                                    setState(
                                      () => _draft = _draft.copyWith(
                                        models: list,
                                      ),
                                    );
                                  },
                            icon: Icon(
                              Icons.delete_outline_rounded,
                              color: scheme.error,
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(
              child: _status.isNotEmpty
                  ? Text(
                      _status,
                      style: textTheme.bodyMedium?.copyWith(
                        color: scheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
            const SizedBox(width: 12),
            FilledButton.icon(
              key: const Key('delegation-save-button'),
              onPressed: _saving ? null : _save,
              icon: _saving
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: ThrottledSpinner(strokeWidth: 2),
                    )
                  : const Icon(Icons.save_rounded, size: 18),
              label: Text(_saving ? 'Đang lưu…' : 'Lưu cấu hình'),
            ),
          ],
        ),
      ],
    );
  }
}

class _Card extends StatelessWidget {
  const _Card({required this.title, required this.child, this.trailing});

  final String title;
  final Widget child;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    return Material(
      color: scheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.4)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    style: Theme.of(context).textTheme.titleMedium
                        ?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
                ?trailing,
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

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final scheme = context.scheme;
    final prefix = keyPrefix;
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
        IconButton.outlined(
          key: prefix == null ? null : Key('$prefix-dec'),
          onPressed: enabled && value > min
              ? () => onChanged((value - step).clamp(min, max))
              : null,
          icon: const Icon(Icons.remove_rounded, size: 18),
        ),
        ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 40),
          child: Text(
            valueLabel?.call(value) ?? '$value',
            key: prefix == null ? null : Key('$prefix-value'),
            textAlign: TextAlign.center,
            style: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
          ),
        ),
        IconButton.outlined(
          key: prefix == null ? null : Key('$prefix-inc'),
          onPressed: enabled && value < max
              ? () => onChanged((value + step).clamp(min, max))
              : null,
          icon: const Icon(Icons.add_rounded, size: 18),
        ),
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
