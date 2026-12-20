import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/features/bridge/domain/peer_models.dart';
import 'package:muop_agent/features/chat/domain/model_groups.dart';

/// Bộ chọn model hai cấp: nhóm model (ví dụ "Claude Sonnet 5.5") và mức suy luận (Low, Medium...).
/// Giá trị là id đầy đủ của model (kèm mức), giống menu model của khung chat.
/// Chọn nhóm mới giữ mức đang chọn nếu nhóm đó có, không thì lấy mức mặc định.
class ModelSelectFields extends StatelessWidget {
  const ModelSelectFields({
    super.key,
    required this.keyPrefix,
    required this.availableModels,
    required this.modelLabels,
    required this.effortLevels,
    required this.selectedModel,
    required this.onChanged,
    this.enabled = true,
    this.labelText = 'Model',
  });

  /// Tiền tố cho `Key` của hai ô chọn (ví dụ `share` → `share-model`, `share-effort-<nhóm>`)
  final String keyPrefix;
  final List<String> availableModels;
  final Map<String, String> modelLabels;
  final List<String> effortLevels;

  /// Id đầy đủ đang chọn (có mức)
  final String selectedModel;
  final ValueChanged<String> onChanged;
  final bool enabled;
  final String labelText;

  @override
  Widget build(BuildContext context) {
    final levels = resolveEffortLevels(effortLevels);
    final groups = sortModelGroupsForSelection(
      groupModels(availableModels, modelLabels, effortLevels: levels),
    );
    final current = groups
        .where((g) => g.options.any((o) => o.id == selectedModel))
        .firstOrNull;
    final currentEffort = current?.options
        .where((o) => o.id == selectedModel)
        .firstOrNull
        ?.effort;
    String groupLabel(ModelGroup g) =>
        isPeerModel(g.id) ? '${g.label} (máy phụ)' : g.label;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          flex: 3,
          child: DropdownButtonFormField<String>(
            key: Key('$keyPrefix-model'),
            initialValue: current?.id,
            isExpanded: true,
            decoration: InputDecoration(
              labelText: labelText,
              border: const OutlineInputBorder(),
            ),
            hint: Text(
              groups.isEmpty ? 'Chưa tải được danh sách model' : 'Chọn model',
            ),
            items: [
              for (final g in groups)
                DropdownMenuItem(
                  value: g.id,
                  child: Text(
                    groupLabel(g),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: enabled && groups.isNotEmpty
                ? (id) {
                    if (id == null) return;
                    final group = groups.firstWhere((g) => g.id == id);
                    onChanged(
                      group.preferredOption(currentEffort: currentEffort).id,
                    );
                  }
                : null,
          ),
        ),
        if (current != null && current.hasEffortChoices) ...[
          const SizedBox(width: 8),
          Expanded(
            flex: 2,
            child: DropdownButtonFormField<String>(
              key: ValueKey('$keyPrefix-effort-${current.id}'),
              initialValue: selectedModel,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: 'Mức suy luận',
                border: OutlineInputBorder(),
              ),
              items: [
                for (final o in current.options)
                  DropdownMenuItem(
                    value: o.id,
                    child: Text(ModelGroup.effortLabel(o.effort ?? '—')),
                  ),
              ],
              onChanged: enabled
                  ? (id) {
                      if (id != null) onChanged(id);
                    }
                  : null,
            ),
          ),
        ],
      ],
    );
  }
}
