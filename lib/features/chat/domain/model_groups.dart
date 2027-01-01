/// Gom các id model thành nhóm theo tên, và tách mức suy luận (effort) ở cuối id.
///
/// Ví dụ với `agy:gemini-4-argon-medium`, `agy:gemini-4-argon-high`:
/// - nhóm `agy:gemini-4-argon` (nhãn "Gemini 4 Argon")
/// - các mức `low`, `medium`, `high`, `xhigh`, `max` lấy từ hậu tố id.
///
/// Model không có hậu tố mức (ví dụ `claude-cli:claude-sonnet-5-5`) là nhóm có một lựa chọn.
library;

/// Mức suy luận dự phòng, chỉ dùng khi server chưa gửi danh sách mức (`effortLevels` trong meta).
/// Nguồn chính là CLI của server (`claude --help`), nên danh sách thực tế do server quyết định.
const List<String> kFallbackEffortLevels = [
  'low',
  'medium',
  'high',
  'xhigh',
  'max',
];

/// Danh sách mức đang dùng: lấy từ server, hoặc dự phòng khi server chưa gửi
List<String> resolveEffortLevels(List<String> fromServer) =>
    fromServer.isEmpty ? kFallbackEffortLevels : fromServer;

/// Mức mặc định khi chọn một nhóm
const String kDefaultModelEffort = 'medium';

class ModelOption {
  const ModelOption({
    required this.id,
    required this.groupId,
    required this.effort,
    required this.label,
  });

  /// Id đầy đủ gửi lên server, ví dụ `agy:gemini-4-argon-medium`
  final String id;

  /// Id nhóm (không có hậu tố mức), ví dụ `agy:gemini-4-argon`
  final String groupId;

  /// Mức suy luận, null nếu model không có mức
  final String? effort;

  /// Nhãn hiển thị đầy đủ từ server (nếu có)
  final String label;
}

class ModelGroup {
  const ModelGroup({
    required this.id,
    required this.label,
    required this.options,
  });

  final String id;
  final String label;

  /// Các lựa chọn trong nhóm, sắp theo mức tăng dần
  final List<ModelOption> options;

  bool get hasEffortChoices =>
      options.length > 1 || options.first.effort != null;

  /// Lựa chọn có đúng mức [effort]; null nếu nhóm không có mức đó
  ModelOption? optionWithEffort(String? effort) {
    for (final option in options) {
      if (option.effort == effort) return option;
    }
    return null;
  }

  /// Lựa chọn nên dùng khi chuyển sang nhóm này: giữ nguyên mức [currentEffort] nếu có,
  /// không thì lấy mức mặc định [kDefaultModelEffort], cuối cùng là lựa chọn đầu tiên.
  ModelOption preferredOption({String? currentEffort}) {
    return optionWithEffort(currentEffort) ??
        optionWithEffort(kDefaultModelEffort) ??
        options.first;
  }

  /// Chữ hoa đầu cho mức, ví dụ `xhigh` → `XHigh`, `medium` → `Medium`
  static String effortLabel(String effort) {
    if (effort == 'xhigh') return 'XHigh';
    if (effort.isEmpty) return effort;
    return effort[0].toUpperCase() + effort.substring(1);
  }
}

/// Hằng định danh provider và tiền tố id model của `opencode`.
const String kOpencodeProvider = 'opencode';
const String kOpencodeModelPrefix = 'opencode:';

/// Mức suy luận riêng của Codex (`codex app-server`: `none`, `minimal`, `low`, `medium`, `high`, `xhigh`).
const List<String> kCodexEffortLevels = [
  'none',
  'minimal',
  'low',
  'medium',
  'high',
  'xhigh',
];

String _bareModelId(String id) {
  final raw = id;
  final colon = raw.indexOf(':');
  return colon < 0 ? raw : raw.substring(colon + 1);
}

bool isCodexModelId(String id) {
  final raw = id.toLowerCase();
  return raw.startsWith('codex:') ||
      raw.startsWith('codex-cli:') ||
      RegExp(r'^(gpt[-_ ]|o[1-9](?:[-_ ]|$))').hasMatch(raw);
}

bool isOpencodeModelId(String id) =>
    id.trim().toLowerCase().startsWith(kOpencodeModelPrefix);

/// Kết quả bóc tách id model `opencode:<providerID>/<modelID>[#<variant>]`.
/// Lưu ý: `<modelID>` có thể chứa `/` (ví dụ `opencode:foo/a/b@rev#low`).
({String providerId, String modelId, String? variant, String baseId})?
parseOpencodeModelId(String rawId) {
  final trimmed = rawId.trim();
  if (!trimmed.toLowerCase().startsWith(kOpencodeModelPrefix)) return null;
  final spec = trimmed.substring(kOpencodeModelPrefix.length);
  if (spec.isEmpty || RegExp(r'\s').hasMatch(spec)) return null;
  final hash = spec.indexOf('#');
  final base = hash < 0 ? spec : spec.substring(0, hash);
  final variant = hash < 0 ? null : spec.substring(hash + 1);
  if (variant != null && (variant.isEmpty || variant.contains('#'))) {
    return null;
  }
  final slash = base.indexOf('/');
  if (slash <= 0 || slash >= base.length - 1) return null;
  final providerId = base.substring(0, slash);
  final modelId = base.substring(slash + 1);
  if (providerId.isEmpty || modelId.isEmpty) return null;
  return (
    providerId: providerId,
    modelId: modelId,
    variant: variant,
    baseId: '$kOpencodeModelPrefix$base',
  );
}

/// Lấy `providerID` bên trong id model `opencode:<providerID>/<modelID>[#<variant>]`, rỗng nếu không hợp lệ.
String opencodeProviderIdOf(String id) =>
    parseOpencodeModelId(id)?.providerId ?? '';

/// Nhãn hiển thị gọn cho `providerID` trong bộ chọn model opencode (`opencode`, `muse`, …).
String opencodeProviderLabel(String providerId) {
  final raw = providerId.trim();
  if (raw.isEmpty) return 'opencode';
  switch (raw.toLowerCase()) {
    case 'opencode':
      return 'opencode';
    case 'openai':
      return 'OpenAI';
    case 'anthropic':
      return 'Anthropic';
    case 'google':
      return 'Google';
    case 'openrouter':
      return 'OpenRouter';
    case 'deepseek':
      return 'DeepSeek';
    case 'github':
    case 'github-copilot':
      return 'GitHub Copilot';
    case 'xai':
      return 'xAI';
    default:
      final parts = raw
          .split(RegExp(r'[-_\s]+'))
          .where((p) => p.isNotEmpty)
          .map(_modelWord);
      return parts.isEmpty ? raw : parts.join(' ');
  }
}

/// Bỏ hậu tố `#<variant>` ở cuối nhãn model opencode do server gửi (vd. `DeepSeek V4.1#low` → `DeepSeek V4.1`).
String _stripOpencodeVariantFromLabel(String label) {
  final trimmed = label.trim();
  final hash = trimmed.lastIndexOf('#');
  if (hash <= 0) return trimmed;
  final suffix = trimmed.substring(hash + 1).trim();
  if (suffix.isEmpty || suffix.contains(' ')) return trimmed;
  return trimmed.substring(0, hash).trim();
}

String _formatOpencodeModelName(String modelId) {
  final cleaned = modelId.trim();
  if (cleaned.isEmpty) return '';
  final words = cleaned
      .split(RegExp(r'[/\-_\s]+'))
      .where((w) => w.isNotEmpty)
      .map(_modelWord);
  return words.isEmpty ? cleaned : words.join(' ');
}

List<String> _effectiveLevelsFor(String id, List<String> levels) {
  if (!isCodexModelId(id)) return levels;
  final merged = [...kCodexEffortLevels];
  for (final l in levels) {
    if (!merged.contains(l)) merged.add(l);
  }
  return merged;
}

/// Ký tự tách tài khoản sandbox khỏi id model (`claude-cli:x-high@sb-1`), khớp `ACCOUNT_SEP` của server.
const String kModelAccountSeparator = '@';

final RegExp _accountIdPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]*$');

/// Model có tiền tố provider (`agy:`, `claude-cli:`, `codex:`) nên gắn được tài khoản sandbox.
bool modelSupportsAccount(String id) {
  final raw = id.trim();
  return raw.startsWith('agy:') ||
      raw.startsWith('claude-cli:') ||
      raw.startsWith('codex:');
}

/// Tách hậu tố tài khoản sandbox khỏi id model, giống `split_account` của server:
/// `claude-cli:x-high@sb-1` → (`claude-cli:x-high`, `sb-1`). Id không có tiền tố provider, không có hậu
/// tố, hậu tố rỗng, `main` hoặc không hợp lệ thì trả nguyên id và `null`.
({String base, String? accountId}) splitModelAccount(String id) {
  final raw = id.trim();
  if (!modelSupportsAccount(raw)) return (base: raw, accountId: null);
  final at = raw.lastIndexOf(kModelAccountSeparator);
  if (at < 0) return (base: raw, accountId: null);
  final account = raw.substring(at + 1).trim();
  final base = raw.substring(0, at);
  if (account.isEmpty || account.toLowerCase() == 'main') {
    return (base: base, accountId: null);
  }
  if (!_accountIdPattern.hasMatch(account)) {
    return (base: raw, accountId: null);
  }
  return (base: base, accountId: account);
}

/// Gắn tài khoản sandbox vào id model để gửi lên server (`claude-cli:x@sb-1`). Tài khoản rỗng/`null`/`main`
/// hoặc model không có tiền tố provider thì giữ id gốc (đã bỏ hậu tố cũ nếu có).
String qualifyModelAccount(String id, String? accountId) {
  final base = splitModelAccount(id).base;
  final account = (accountId ?? '').trim();
  if (account.isEmpty ||
      account.toLowerCase() == 'main' ||
      !modelSupportsAccount(base)) {
    return base;
  }
  return '$base$kModelAccountSeparator$account';
}

/// Tách một id model thành (id nhóm, mức). Mức là null nếu id không có hậu tố mức.
/// Hậu tố tài khoản sandbox (`@sb-1`) được bỏ trước khi tách mức.
/// Với `opencode:<providerID>/<modelID>[#<variant>]`, biến thể nằm sau `#` (không tách theo dấu `-`).
({String groupId, String? effort}) parseModelId(
  String rawId, {
  List<String> levels = kFallbackEffortLevels,
}) {
  if (isOpencodeModelId(rawId)) {
    final trimmed = rawId.trim();
    final parsed = parseOpencodeModelId(trimmed);
    if (parsed != null) {
      return (groupId: parsed.baseId, effort: parsed.variant);
    }
    return (groupId: trimmed, effort: null);
  }
  final id = splitModelAccount(rawId).base;
  final effectiveLevels = _effectiveLevelsFor(id, levels);
  final colon = id.indexOf(':');
  final prefix = colon >= 0 ? id.substring(0, colon + 1) : '';
  final rest = id.substring(prefix.length);
  final dash = rest.lastIndexOf('-');
  if (dash > 0) {
    final suffix = rest.substring(dash + 1);
    if (effectiveLevels.contains(suffix)) {
      return (groupId: '$prefix${rest.substring(0, dash)}', effort: suffix);
    }
  }
  return (groupId: id, effort: null);
}

/// Bỏ phần nhãn trong ngoặc ở cuối, ví dụ `Gemini 4 Argon (Medium)` → `Gemini 4 Argon`
/// Chỉ bỏ ngoặc khi nội dung trong ngoặc là một mức suy luận. Ngoặc chứa tên biến thể
/// (ví dụ `Orchestrator (Carbon)`) được giữ lại, nếu không các biến thể sẽ trùng tên trong menu.
String _stripEffortSuffixFromLabel(String label, List<String> levels) {
  final match = RegExp(r'\s*\(([^()]*)\)\s*$').firstMatch(label);
  if (match == null) return label.trim();
  final inside = match.group(1)!.trim().toLowerCase();
  final isEffort = levels.any((level) => level.toLowerCase() == inside);
  return (isEffort ? label.substring(0, match.start) : label).trim();
}

String _modelWord(String word) => switch (word.toLowerCase()) {
  'gpt' => 'GPT',
  'oss' => 'OSS',
  _ => word[0].toUpperCase() + word.substring(1),
};

/// Base model name. The wire id is kept separately for selection and sends.
String _groupLabel(String groupId, String advertised, List<String> levels) {
  final bare = _bareModelId(groupId);
  final rawLabel = isOpencodeModelId(groupId)
      ? _stripOpencodeVariantFromLabel(advertised)
      : advertised;
  final label = _stripEffortSuffixFromLabel(rawLabel, levels);
  if (bare.isEmpty) {
    return switch (groupId) {
      'codex:' || 'codex-cli:' => 'Codex',
      'claude-cli:' => 'Claude Code',
      'agy:' => 'Antigravity',
      'opencode:' => 'opencode',
      _ => label,
    };
  }
  if (isOpencodeModelId(groupId)) {
    if (label.isNotEmpty) return label;
    final parsed = parseOpencodeModelId(groupId);
    if (parsed != null) return _formatOpencodeModelName(parsed.modelId);
  }
  if (label.isNotEmpty &&
      (!isCodexModelId(groupId) ||
          (!RegExp(r'^gpt[-_ ]', caseSensitive: false).hasMatch(bare) &&
              label.toLowerCase() != bare.toLowerCase()))) {
    return label;
  }
  if (bare == 'agy') return 'Antigravity';
  if (bare == 'claude-cli') return 'Claude Code';
  if (bare == 'codex' || bare == 'codex-cli') return 'Codex';
  if (bare == 'opencode') return 'opencode';

  final words = bare.split(RegExp(r'[-_\s]+')).where((w) => w.isNotEmpty);
  if (bare.startsWith('claude-')) {
    final parts = words.skip(1);
    final version = parts.where((part) => RegExp(r'^\d{1,2}$').hasMatch(part));
    final family = parts.where((part) => RegExp(r'^[A-Za-z]').hasMatch(part));
    return [
      'Claude',
      if (family.isNotEmpty) _modelWord(family.first),
      if (version.isNotEmpty) version.join('.'),
    ].join(' ');
  }
  return words
      .map(
        isCodexModelId(groupId)
            ? _modelWord
            : (word) => word[0].toUpperCase() + word.substring(1),
      )
      .join(' ');
}

/// Human-readable model and effort, using the saved effort ahead of any suffix.
/// Với bước `opencode` (server ghi `model` là `<providerID>/<modelID>` không có tiền tố `opencode:`),
/// truyền [provider]: `'opencode'` để tra nhãn và định dạng đúng.
String formatModelDisplay(
  String id, {
  Map<String, String> labels = const {},
  List<String> effortLevels = kFallbackEffortLevels,
  String explicitEffort = '',
  bool includeEffort = true,
  String provider = '',
}) {
  final cleanedInput = id.trim();
  if (cleanedInput.isEmpty) return '';
  final isOpencode =
      isOpencodeModelId(cleanedInput) ||
      provider.trim().toLowerCase() == kOpencodeProvider;
  if (isOpencode) {
    final normalized = isOpencodeModelId(cleanedInput)
        ? cleanedInput
        : '$kOpencodeModelPrefix$cleanedInput';
    final parsed = parseModelId(normalized, levels: effortLevels);
    final effort = explicitEffort.trim().isNotEmpty
        ? explicitEffort.trim().toLowerCase()
        : parsed.effort;
    final keys = <String>[
      normalized,
      if (effort != null) '${parsed.groupId}#$effort',
      parsed.groupId,
      cleanedInput,
    ];
    final label = keys
        .map((key) => labels[key] ?? '')
        .firstWhere((v) => v.trim().isNotEmpty, orElse: () => '');
    final name = _groupLabel(parsed.groupId, label, effortLevels);
    final shownEffort = effort != null && effort.isNotEmpty ? effort : null;
    return includeEffort && shownEffort != null && name.isNotEmpty
        ? '$name (${ModelGroup.effortLabel(shownEffort)})'
        : name;
  }
  final raw = splitModelAccount(cleanedInput).base;
  if (raw.isEmpty) return '';
  final baseId = raw;
  final levels = _effectiveLevelsFor(raw, effortLevels);
  final parsed = parseModelId(raw, levels: levels);
  final effort = explicitEffort.trim().isNotEmpty
      ? explicitEffort.trim().toLowerCase()
      : parsed.effort;
  final qualified = baseId.contains(':')
      ? [baseId]
      : [
          baseId,
          if (isCodexModelId(baseId)) 'codex:$baseId',
          if (baseId.startsWith('claude-')) 'claude-cli:$baseId',
          'agy:$baseId',
        ];
  if (effort != null && parsed.effort == null) {
    qualified.insertAll(0, [for (final key in qualified) '$key-$effort']);
  }
  final label = [raw, parsed.groupId, ...qualified]
      .map((key) => labels[key] ?? '')
      .firstWhere((v) => v.trim().isNotEmpty, orElse: () => '');
  final name = _groupLabel(parsed.groupId, label, levels);
  final advertisedEffort = RegExp(r'\(([^()]*)\)\s*$')
      .firstMatch(label)
      ?.group(1)
      ?.trim()
      .toLowerCase();
  final shownEffort =
      effort ?? (levels.contains(advertisedEffort) ? advertisedEffort : null);
  return includeEffort && shownEffort != null && name.isNotEmpty
      ? '$name (${ModelGroup.effortLabel(shownEffort)})'
      : name;
}

/// Gom danh sách model thành nhóm, giữ thứ tự xuất hiện lần đầu.
/// [labels] là nhãn hiển thị theo id đầy đủ, có thể rỗng.
List<ModelGroup> groupModels(
  Iterable<String> models,
  Map<String, String> labels, {
  List<String> effortLevels = kFallbackEffortLevels,
}) {
  final order = <String>[];
  final byGroup = <String, List<ModelOption>>{};
  for (final id in models) {
    final parsed = parseModelId(id, levels: effortLevels);
    final option = ModelOption(
      id: id,
      groupId: parsed.groupId,
      effort: parsed.effort,
      label: labels[id] ?? '',
    );
    byGroup
        .putIfAbsent(parsed.groupId, () {
          order.add(parsed.groupId);
          return <ModelOption>[];
        })
        .add(option);
  }

  return [
    for (final groupId in order)
      () {
        final isOpencode = isOpencodeModelId(groupId);
        final groupLevels = isOpencode
            ? const [
                'none',
                'minimal',
                'low',
                'medium',
                'high',
                'xhigh',
                'max',
              ]
            : _effectiveLevelsFor(groupId, effortLevels);
        final options = byGroup[groupId]!
          ..sort(
            (a, b) => _effortRank(
              a.effort,
              groupLevels,
            ).compareTo(_effortRank(b.effort, groupLevels)),
          );
        final sample = options.firstWhere(
          (o) => o.label.isNotEmpty,
          orElse: () => options.first,
        );
        final label = _groupLabel(groupId, sample.label, groupLevels);
        return ModelGroup(id: groupId, label: label, options: options);
      }(),
  ];
}

int _effortRank(String? effort, List<String> levels) {
  if (effort == null) return -1;
  final idx = levels.indexOf(effort.toLowerCase());
  return idx < 0 ? levels.length : idx;
}

/// Kiểm tra một nhóm model agy có phải họ Gemini (không phải Orchestrator) để xếp ưu tiên lên trên.
bool isPriorityGeminiGroup(ModelGroup group) {
  var rawId = group.id.toLowerCase();
  if (rawId.startsWith('agy:')) rawId = rawId.substring('agy:'.length);
  final lowerLabel = group.label.trim().toLowerCase();
  final isOrchestrator =
      rawId.contains('orchestrator') || lowerLabel.contains('orchestrator');
  if (isOrchestrator) return false;
  return rawId.startsWith('gemini-') ||
      rawId.startsWith('gemini_') ||
      lowerLabel.startsWith('gemini');
}

int _selectionSectionRank(ModelGroup group) {
  final raw = group.id;
  if (raw.startsWith('claude-cli:')) return 0;
  if (raw.startsWith('codex:')) return 2;
  if (isOpencodeModelId(raw)) return 3;
  return 1;
}

/// Sắp xếp các nhóm model cho menu chọn model:
/// - Giữ thứ tự 4 khối: Claude → Antigravity → Codex → opencode.
/// - Trong khối Antigravity (agy), đưa các model Gemini lên trên trước các model khác.
/// - Trong khối opencode, gom theo `providerID` (`opencode` trước, rồi theo bảng chữ cái),
///   giữ nguyên thứ tự tương đối trong từng nhóm con.
List<ModelGroup> sortModelGroupsForSelection(List<ModelGroup> groups) {
  final indexed = <(int idx, ModelGroup group)>[
    for (var i = 0; i < groups.length; i++) (i, groups[i]),
  ];
  indexed.sort((a, b) {
    final secA = _selectionSectionRank(a.$2);
    final secB = _selectionSectionRank(b.$2);
    if (secA != secB) return secA.compareTo(secB);
    // Trong khối Antigravity (rank 1): ưu tiên Gemini lên trên
    if (secA == 1) {
      final priA = isPriorityGeminiGroup(a.$2) ? 0 : 1;
      final priB = isPriorityGeminiGroup(b.$2) ? 0 : 1;
      if (priA != priB) return priA.compareTo(priB);
    }
    // Trong khối opencode (rank 3): gom theo providerID ('opencode' lên đầu, sau đó theo tên)
    if (secA == 3) {
      final pidA = opencodeProviderIdOf(a.$2.id).toLowerCase();
      final pidB = opencodeProviderIdOf(b.$2.id).toLowerCase();
      if (pidA != pidB) {
        if (pidA == kOpencodeProvider) return -1;
        if (pidB == kOpencodeProvider) return 1;
        return pidA.compareTo(pidB);
      }
    }
    return a.$1.compareTo(b.$1);
  });
  return [for (final item in indexed) item.$2];
}
