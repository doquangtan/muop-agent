/// Phân rã cửa sổ ngữ cảnh của một conversation (giống lệnh `/context`).
///
/// Dữ liệu do máy chủ tính (`GET /api/session/context`). Claude trả số đếm thật của CLI; agy lấy
/// `tokenBreakdown` + `promptSections` của hub (dự phòng ước tính theo file trên đĩa khi hub không
/// khả dụng); Codex ước tính theo file và thành phần từ file rollout đầy đủ khớp về tổng token thật.
library;

int _int(Object? v) => v is num ? v.toInt() : 0;
double _double(Object? v) => v is num ? v.toDouble() : 0;
String _str(Object? v) => v is String ? v : '';

String _oneDecimal(double v) {
  final s = v.toStringAsFixed(1);
  return (s.endsWith('.0') ? s.substring(0, s.length - 2) : s).replaceAll(
    '.',
    ',',
  );
}

/// Một nhóm token trên thanh tổng quan. [kind]: `used` | `deferred` | `buffer` | `free`.
class ContextCategory {
  const ContextCategory({
    required this.id,
    required this.name,
    required this.tokens,
    required this.kind,
  });

  factory ContextCategory.fromJson(Map<String, dynamic> j) => ContextCategory(
    id: _str(j['id']),
    name: _str(j['name']),
    tokens: _int(j['tokens']),
    kind: _str(j['kind']),
  );

  final String id;
  final String name;
  final int tokens;
  final String kind;

  bool get isUsed => kind == 'used';
  bool get isFree => kind == 'free';
  bool get isBuffer => kind == 'buffer';
  bool get isDeferred => kind == 'deferred';
}

/// Một dòng chi tiết trong nhóm (file bộ nhớ, tool MCP, skill...).
class ContextItem {
  const ContextItem({
    required this.name,
    required this.detail,
    required this.tokens,
    required this.deferred,
  });

  factory ContextItem.fromJson(Map<String, dynamic> j) => ContextItem(
    name: _str(j['name']),
    detail: _str(j['detail']),
    tokens: _int(j['tokens']),
    deferred: j['deferred'] == true,
  );

  final String name;
  final String detail;
  final int tokens;

  /// `true` nếu chưa nạp vào context (tool MCP trì hoãn): không tính vào tổng
  final bool deferred;
}

class ContextSection {
  const ContextSection({
    required this.id,
    required this.title,
    required this.totalTokens,
    required this.items,
  });

  factory ContextSection.fromJson(Map<String, dynamic> j) => ContextSection(
    id: _str(j['id']),
    title: _str(j['title']),
    totalTokens: _int(j['totalTokens']),
    items: [
      for (final i in (j['items'] as List<dynamic>? ?? const []))
        ContextItem.fromJson(i as Map<String, dynamic>),
    ],
  );

  final String id;
  final String title;
  final int totalTokens;
  final List<ContextItem> items;
}

class ContextToolUsage {
  const ContextToolUsage({
    required this.name,
    required this.callTokens,
    required this.resultTokens,
  });

  factory ContextToolUsage.fromJson(Map<String, dynamic> j) => ContextToolUsage(
    name: _str(j['name']),
    callTokens: _int(j['callTokens']),
    resultTokens: _int(j['resultTokens']),
  );

  final String name;
  final int callTokens;
  final int resultTokens;

  int get total => callTokens + resultTokens;
}

/// Thành phần của phần "Tin nhắn".
class ContextMessages {
  const ContextMessages({
    required this.userTokens,
    required this.assistantTokens,
    required this.thinkingTokens,
    required this.toolCallTokens,
    required this.toolResultTokens,
    required this.attachmentTokens,
    required this.otherTokens,
    required this.tools,
    required this.attachments,
  });

  factory ContextMessages.fromJson(Map<String, dynamic> j) => ContextMessages(
    userTokens: _int(j['userTokens']),
    assistantTokens: _int(j['assistantTokens']),
    thinkingTokens: _int(j['thinkingTokens']),
    toolCallTokens: _int(j['toolCallTokens']),
    toolResultTokens: _int(j['toolResultTokens']),
    attachmentTokens: _int(j['attachmentTokens']),
    otherTokens: _int(j['otherTokens']),
    tools: [
      for (final t in (j['tools'] as List<dynamic>? ?? const []))
        ContextToolUsage.fromJson(t as Map<String, dynamic>),
    ],
    attachments: [
      for (final a in (j['attachments'] as List<dynamic>? ?? const []))
        ContextItem.fromJson(a as Map<String, dynamic>),
    ],
  );

  final int userTokens;
  final int assistantTokens;
  final int thinkingTokens;
  final int toolCallTokens;
  final int toolResultTokens;
  final int attachmentTokens;

  /// Phần chưa gán được cho loại nào
  final int otherTokens;
  final List<ContextToolUsage> tools;
  final List<ContextItem> attachments;

  int get total =>
      userTokens +
      assistantTokens +
      thinkingTokens +
      toolCallTokens +
      toolResultTokens +
      attachmentTokens +
      otherTokens;
}

/// Một nguồn ăn token cụ thể (file hướng dẫn, bộ nhớ, skill, MCP, tin nhắn...).
class ContextSource {
  const ContextSource({
    this.id = '',
    this.group = '',
    this.label = '',
    this.path = '',
    this.bytes = 0,
    this.tokens = 0,
    this.percent = 0,
    this.estimated = false,
    this.deferred = false,
    this.note = '',
  });

  factory ContextSource.fromJson(Map<String, dynamic> j) => ContextSource(
    id: _str(j['id']),
    group: _str(j['group']),
    label: _str(j['label']),
    path: _str(j['path']),
    bytes: _int(j['bytes']),
    tokens: _int(j['tokens']),
    percent: _double(j['percent']),
    estimated: j['estimated'] == true,
    deferred: j['deferred'] == true,
    note: _str(j['note']),
  );

  final String id;

  /// `instructions` | `memory` | `skill` | `mcp` | `system` | `attachment` | `message` | `file`
  final String group;
  final String label;
  final String path;
  final int bytes;
  final int tokens;

  /// Tỷ lệ phần trăm trên cửa sổ ngữ cảnh (0..100).
  final double percent;
  final bool estimated;
  final bool deferred;
  final String note;

  /// Dung lượng dễ đọc kiểu Việt (`378,1 KB`, `512 B`, `1,5 MB`); `bytes <= 0` trả rỗng.
  String get sizeLabel {
    if (bytes <= 0) return '';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${_oneDecimal(bytes / 1024)} KB';
    return '${_oneDecimal(bytes / (1024 * 1024))} MB';
  }
}

/// Gợi ý tối ưu cửa sổ ngữ cảnh. [severity]: `warn` | `info`.
class ContextHint {
  const ContextHint({
    this.severity = '',
    this.sourceId = '',
    this.title = '',
    this.detail = '',
  });

  factory ContextHint.fromJson(Map<String, dynamic> j) => ContextHint(
    severity: _str(j['severity']),
    sourceId: _str(j['sourceId']),
    title: _str(j['title']),
    detail: _str(j['detail']),
  );

  /// `warn` | `info`
  final String severity;
  final String sourceId;
  final String title;
  final String detail;
}

class ContextUsage {
  const ContextUsage({
    required this.ok,
    required this.error,
    required this.conversationId,
    required this.provider,
    required this.model,
    required this.estimated,
    required this.sourceNote,
    required this.totalTokens,
    required this.maxTokens,
    required this.percentage,
    required this.autoCompactThreshold,
    required this.categories,
    required this.messages,
    required this.sections,
    required this.fetchedAt,
    this.sources = const [],
    this.hints = const [],
  });

  /// Lỗi phía client (mất kết nối, trả lời không đọc được)
  factory ContextUsage.failure(String conversationId, String error) =>
      ContextUsage(
        ok: false,
        error: error,
        conversationId: conversationId,
        provider: '',
        model: '',
        estimated: false,
        sourceNote: '',
        totalTokens: 0,
        maxTokens: 0,
        percentage: 0,
        autoCompactThreshold: null,
        categories: const [],
        messages: null,
        sections: const [],
        fetchedAt: '',
      );

  factory ContextUsage.fromJson(Map<String, dynamic> j) {
    final messages = j['messages'];
    final threshold = j['autoCompactThreshold'];
    return ContextUsage(
      ok: j['ok'] == true,
      error: _str(j['error']),
      conversationId: _str(j['conversationId']),
      provider: _str(j['provider']),
      model: _str(j['model']),
      estimated: j['estimated'] == true,
      sourceNote: _str(j['sourceNote']),
      totalTokens: _int(j['totalTokens']),
      maxTokens: _int(j['maxTokens']),
      percentage: _double(j['percentage']),
      autoCompactThreshold: threshold is num ? threshold.toInt() : null,
      categories: [
        for (final c in (j['categories'] as List<dynamic>? ?? const []))
          ContextCategory.fromJson(c as Map<String, dynamic>),
      ],
      messages: messages is Map<String, dynamic>
          ? ContextMessages.fromJson(messages)
          : null,
      sections: [
        for (final s in (j['sections'] as List<dynamic>? ?? const []))
          ContextSection.fromJson(s as Map<String, dynamic>),
      ],
      fetchedAt: _str(j['fetchedAt']),
      sources: [
        for (final s in (j['sources'] as List<dynamic>? ?? const []))
          if (s is Map<String, dynamic>) ContextSource.fromJson(s),
      ],
      hints: [
        for (final h in (j['hints'] as List<dynamic>? ?? const []))
          if (h is Map<String, dynamic>) ContextHint.fromJson(h),
      ],
    );
  }

  final bool ok;
  final String error;
  final String conversationId;

  /// `claude-cli` | `agy` | `codex` | `opencode`
  final String provider;
  final String model;

  /// `true`: chỉ tổng token là số đo thật, các thành phần là ước tính
  final bool estimated;
  final String sourceNote;
  final int totalTokens;
  final int maxTokens;
  final double percentage;

  /// Mức token mà CLI tự nén ngữ cảnh (chỉ Claude)
  final int? autoCompactThreshold;
  final List<ContextCategory> categories;
  final ContextMessages? messages;
  final List<ContextSection> sections;
  final String fetchedAt;
  final List<ContextSource> sources;
  final List<ContextHint> hints;

  /// Tối đa [n] nguồn đang chiếm nhiều token nhất (bỏ mục `deferred` và `tokens == 0`).
  List<ContextSource> topSources(int n) {
    if (n <= 0) return const [];
    final list = [
      for (final s in sources)
        if (!s.deferred && s.tokens > 0) s,
    ]..sort((a, b) => b.tokens.compareTo(a.tokens));
    return list.length <= n ? list : list.sublist(0, n);
  }
}

/// Nhãn tiếng Việt cho [ContextSource.group]; nhóm lạ trả nguyên chuỗi.
String groupLabel(String group) => switch (group) {
  'instructions' => 'Hướng dẫn project',
  'memory' => 'Bộ nhớ',
  'skill' => 'Skill',
  'mcp' => 'MCP',
  'system' => 'Hệ thống',
  'attachment' => 'Đính kèm',
  'message' => 'Tin nhắn',
  'file' => 'Tệp đã đọc',
  _ => group,
};

/// Định dạng token gọn: `842`, `12,4K`, `1,2M`.
String formatContextTokens(int n) {
  if (n >= 1000000) return '${_oneDecimal(n / 1000000)}M';
  if (n >= 1000) return '${_oneDecimal(n / 1000)}K';
  return '$n';
}
