import 'package:muop_agent/features/bridge/domain/peer_models.dart';
import 'package:muop_agent/features/chat/domain/model_groups.dart';

/// Thông tin model đã tách bạch để hiển thị nhất quán trên mọi giao diện sub-agent:
/// Provider (Claude / Codex / Antigravity), tên model gọn, và mức độ suy nghĩ (effort).
class SubagentModelInfo {
  const SubagentModelInfo({
    required this.rawId,
    required this.providerKey,
    required this.providerLabel,
    required this.modelName,
    required this.effortKey,
    required this.effortLabel,
    this.isPeer = false,
  });

  final String rawId;
  final String providerKey;
  final String providerLabel;
  final String modelName;
  final String effortKey;
  final String effortLabel;
  final bool isPeer;

  bool get hasModel => modelName.isNotEmpty;
  bool get hasEffort => effortKey.isNotEmpty;

  String get displayModel =>
      hasModel ? (isPeer ? '$modelName (máy phụ)' : modelName) : 'Tự động';
}

const List<String> _allKnownEfforts = [
  'none',
  'minimal',
  'low',
  'medium',
  'high',
  'xhigh',
  'max',
];

/// Tách chuỗi model (vd. `codex:gpt-6.2-sol-high`, `claude-cli:claude-opus-4-6-max`,
/// `agy:gemini-3-pro-medium`) cùng `explicitEffort` (nếu có từ rollout/server) thành
/// [SubagentModelInfo] dễ đọc.
SubagentModelInfo parseSubagentModelInfo({
  required String rawModel,
  String explicitEffort = '',
  String fallbackProvider = '',
}) {
  final trimmed = rawModel.trim();
  final isPeer = trimmed.startsWith('peer:');
  final unwrapped = remoteModelId(trimmed);

  String providerKey = '';
  String bare = unwrapped;
  final colon = unwrapped.indexOf(':');
  if (colon >= 0) {
    providerKey = unwrapped.substring(0, colon).toLowerCase();
    bare = unwrapped.substring(colon + 1);
  } else {
    final lower = unwrapped.toLowerCase();
    if (lower.startsWith('claude-')) {
      providerKey = 'claude-cli';
    } else if (lower.startsWith('gpt-') || lower.startsWith('o1') || lower.startsWith('o3') || lower.startsWith('o4')) {
      providerKey = 'codex';
    } else if (lower.startsWith('gemini-')) {
      providerKey = 'agy';
    } else {
      providerKey = fallbackProvider.trim().toLowerCase();
    }
  }

  final parsed = parseModelId(unwrapped, levels: _allKnownEfforts);
  final parsedEffort = (parsed.effort ?? '').trim().toLowerCase();
  final resolvedEffort = explicitEffort.trim().isNotEmpty
      ? explicitEffort.trim().toLowerCase()
      : parsedEffort;

  var groupBare = parsed.groupId;
  final gColon = groupBare.indexOf(':');
  if (gColon >= 0) {
    groupBare = groupBare.substring(gColon + 1);
  }
  if (groupBare.isEmpty) {
    groupBare = bare;
  }

  return SubagentModelInfo(
    rawId: trimmed,
    providerKey: providerKey,
    providerLabel: _providerDisplayLabel(providerKey),
    modelName: _formatModelName(groupBare),
    effortKey: resolvedEffort,
    effortLabel: _effortDisplayLabel(resolvedEffort),
    isPeer: isPeer,
  );
}

String _providerDisplayLabel(String key) {
  switch (key) {
    case 'claude-cli':
    case 'claude':
      return 'Claude';
    case 'codex':
    case 'codex-cli':
      return 'Codex';
    case 'agy':
    case 'antigravity':
      return 'Antigravity';
    default:
      return '';
  }
}

/// Nhãn tiếng Việt + ký hiệu ngắn cho mức độ suy nghĩ.
String _effortDisplayLabel(String effort) {
  switch (effort.toLowerCase()) {
    case 'none':
      return 'Tắt (None)';
    case 'minimal':
      return 'Tối thiểu (Minimal)';
    case 'low':
      return 'Thấp (Low)';
    case 'medium':
      return 'Vừa (Medium)';
    case 'high':
      return 'Cao (High)';
    case 'xhigh':
      return 'Rất cao (XHigh)';
    case 'max':
      return 'Tối đa (Max)';
    case '':
      return 'Mặc định';
    default:
      return ModelGroup.effortLabel(effort);
  }
}

String _formatModelName(String bare) {
  var name = bare.trim();
  if (name.isEmpty) return '';
  if (name.startsWith('claude-')) {
    name = name.substring('claude-'.length);
  }
  final parts = name.split(RegExp(r'[-_]')).where((p) => p.isNotEmpty).toList();
  if (parts.isEmpty) return bare;

  // Giữ nguyên các chuỗi kiểu `gpt-6.2-sol` gọn đẹp: `GPT-6.2 Sol`
  if (parts.first.toLowerCase() == 'gpt' && parts.length >= 2) {
    final version = parts[1];
    final tail = parts
        .skip(2)
        .map((w) => w.length == 1 ? w.toUpperCase() : w[0].toUpperCase() + w.substring(1))
        .join(' ');
    return tail.isEmpty ? 'GPT-$version' : 'GPT-$version $tail';
  }

  final words = <String>[];
  for (final p in parts) {
    if (int.tryParse(p) != null && words.isNotEmpty) {
      words.add(p);
    } else if (p.length <= 2 && RegExp(r'^[a-z]+$').hasMatch(p)) {
      words.add(p.toUpperCase());
    } else {
      words.add(p[0].toUpperCase() + p.substring(1));
    }
  }
  final numericStart = words.indexWhere((w) => int.tryParse(w) != null);
  if (numericStart > 0 &&
      words.sublist(numericStart).every((w) => int.tryParse(w) != null)) {
    final head = words.sublist(0, numericStart).join(' ');
    final version = words.sublist(numericStart).join('.');
    return '$head $version';
  }
  return words.join(' ');
}

/// Định dạng số lượng token ngắn gọn (vd. `12.4k`, `1.2M`, `850`).
String formatCompactTokens(int tokens) {
  if (tokens < 1000) return '$tokens';
  if (tokens < 1000000) return '${(tokens / 1000).toStringAsFixed(1)}k';
  return '${(tokens / 1000000).toStringAsFixed(2)}M';
}

/// Định dạng thời lượng thực thi (vd. `45s`, `2m 15s`, `1h 05m`).
String formatSubagentDuration(Duration d) {
  final total = d.inSeconds < 0 ? 0 : d.inSeconds;
  if (total < 60) return '${total}s';
  final minutes = total ~/ 60;
  if (minutes < 60) return '${minutes}m ${total % 60}s';
  final hours = minutes ~/ 60;
  final remMins = minutes % 60;
  return '${hours}h ${remMins.toString().padLeft(2, '0')}m';
}
