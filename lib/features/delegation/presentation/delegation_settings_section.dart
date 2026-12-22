import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';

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
      widget.repository.fetchAvailableModels(widget.serverAddress),
    ]);
    if (!mounted) return;
    final settings = results[0] as DelegationSettings?;
    final models = results[1] as List<String>;
    if (settings == null) {
      setState(() {
        _loading = false;
        _error = 'Không tải được cấu hình điều phối từ máy chủ.';
        _availableModels = models;
      });
      return;
    }
    setState(() {
      _loading = false;
      _draft = settings;
      _availableModels = models;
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

  Future<void> _showAddModelMenu() async {
    final existing = _draft.models.map((m) => m.model).toSet();
    final choices =
        _availableModels.where((m) => !existing.contains(m)).toList();
    if (choices.isEmpty) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
          content: Text('Tất cả model khả dụng đã có trong bảng ưu tiên.'),
        ),
      );
      return;
    }
    final picked = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(
              title: Text(
                'Chọn model thêm vào bảng ưu tiên',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            for (final m in choices)
              ListTile(
                leading: Icon(
                  m.startsWith('claude-cli:')
                      ? Icons.smart_toy_outlined
                      : Icons.auto_awesome_outlined,
                ),
                title: Text(m),
                onTap: () => Navigator.of(ctx).pop(m),
              ),
          ],
        ),
      ),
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
            Text('Đang tải cấu hình điều phối model…'),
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
                helper:
                    '1 = chỉ PM chính giao việc; 2–4 = sub-agent được phép giao tiếp xuống tầng dưới.',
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
                label: 'Số sub-agent tối đa (maxSubagents)',
                helper:
                    'Tổng số sub-agent được tạo trên toàn bộ cây của một conversation PM.',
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
                helper:
                    'Giới hạn số sub-agent chạy cùng lúc trong một cây conversation (tránh 429).',
                value: _draft.maxConcurrentTotal,
                min: 1,
                max: 10,
                enabled: !_saving,
                onChanged: (v) => setState(() {
                  _status = '';
                  _draft = _draft.copyWith(maxConcurrentTotal: v);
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
                        color: scheme.surfaceContainerHighest
                            .withValues(alpha: 0.45),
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
                                        rule.shortName,
                                        overflow: TextOverflow.ellipsis,
                                        style: textTheme.bodyMedium?.copyWith(
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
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
                                          final list = List<
                                              DelegationModelRule>.of(
                                            _draft.models,
                                          );
                                          list[index] =
                                              rule.copyWith(roleHint: v);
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
                                              final list = List<
                                                  DelegationModelRule>.of(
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
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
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
    required this.label,
    required this.helper,
    required this.value,
    required this.min,
    required this.max,
    required this.enabled,
    required this.onChanged,
  });

  final String label;
  final String helper;
  final int value;
  final int min;
  final int max;
  final bool enabled;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final scheme = context.scheme;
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
          onPressed: enabled && value > min ? () => onChanged(value - 1) : null,
          icon: const Icon(Icons.remove_rounded, size: 18),
        ),
        SizedBox(
          width: 40,
          child: Text(
            '$value',
            textAlign: TextAlign.center,
            style: textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
          ),
        ),
        IconButton.outlined(
          onPressed: enabled && value < max ? () => onChanged(value + 1) : null,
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
              style: Theme.of(context)
                  .textTheme
                  .bodyMedium
                  ?.copyWith(color: textColor),
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}
