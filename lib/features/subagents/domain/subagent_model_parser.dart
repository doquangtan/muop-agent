import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/delegation/domain/account_model.dart';

/// Thông tin model đã tách bạch để hiển thị nhất quán trên mọi giao diện sub-agent:
/// Provider (Claude / Codex / Antigravity / opencode), tên model gọn, và mức độ suy nghĩ (effort).
class SubagentModelInfo {
  const SubagentModelInfo({
    required this.rawId,
    required this.providerKey,
    required this.providerLabel,
    required this.modelName,
    required this.effortKey,
    required this.effortLabel,
    this.accountId,
  });

  final String rawId;
  final String providerKey;
  final String providerLabel;
  final String modelName;
  final String effortKey;
  final String effortLabel;

  /// Tài khoản sandbox gắn ở cuối id model (`...@sb-1`); `null` = tài khoản chính (Main).
  final String? accountId;

  bool get hasModel => modelName.isNotEmpty;
  bool get hasEffort => effortKey.isNotEmpty;

  String get displayModel => hasModel ? modelName : 'Tự động';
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
  String providerKey = '';
  String bare = trimmed;
  final colon = trimmed.indexOf(':');
  if (colon >= 0) {
    providerKey = trimmed.substring(0, colon).toLowerCase();
    bare = trimmed.substring(colon + 1);
  } else {
    final lower = trimmed.toLowerCase();
    if (lower.startsWith('claude-')) {
      providerKey = 'claude-cli';
    } else if (isCodexModelId(lower)) {
      providerKey = 'codex';
    } else if (lower.startsWith('gemini-')) {
      providerKey = 'agy';
    } else {
      providerKey = fallbackProvider.trim().toLowerCase();
    }
  }

  final isOpencode =
      providerKey == kOpencodeProvider || isOpencodeModelId(trimmed);
  final effectiveInput = isOpencode
      ? (isOpencodeModelId(trimmed)
            ? trimmed
            : trimmed.isEmpty
            ? ''
            : '$kOpencodeModelPrefix$trimmed')
      : trimmed;
  final parsed = parseModelId(effectiveInput, levels: _allKnownEfforts);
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

  final String modelName;
  if (isOpencode) {
    modelName = effectiveInput.isEmpty
        ? ''
        : formatModelDisplay(
            effectiveInput,
            includeEffort: false,
            provider: kOpencodeProvider,
          );
  } else if (groupBare.isNotEmpty &&
      (providerKey == 'codex' || providerKey == 'codex-cli')) {
    modelName = formatModelDisplay(parsed.groupId, includeEffort: false);
  } else {
    modelName = _formatModelName(groupBare);
  }

  return SubagentModelInfo(
    rawId: trimmed,
    providerKey: isOpencode ? kOpencodeProvider : providerKey,
    providerLabel: _providerDisplayLabel(
      isOpencode ? kOpencodeProvider : providerKey,
    ),
    modelName: modelName,
    effortKey: resolvedEffort,
    effortLabel: _effortDisplayLabel(resolvedEffort),
    accountId: splitSandboxModel(trimmed).account,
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
    case kOpencodeProvider:
      return 'opencode';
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
