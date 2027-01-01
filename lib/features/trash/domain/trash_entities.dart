/// Conversation đã ẩn (đưa vào thùng rác), kèm metadata lúc ẩn
class TrashConversation {
  const TrashConversation({
    required this.id,
    required this.title,
    required this.projectName,
    required this.projectPath,
    required this.source,
    required this.hiddenAt,
    this.accountId = '',
    this.accountLabel = '',
  });

  final String id;
  final String title;
  final String projectName;
  final String projectPath;

  /// `agy`, `claude-cli`, `codex` hoặc `opencode` (chuỗi rỗng nếu lúc ẩn không đọc được)
  final String source;

  /// Thời điểm ẩn (RFC3339, UTC)
  final String hiddenAt;

  /// Mã tài khoản sandbox (agy, Claude hoặc Codex) của conversation; rỗng = tài khoản chính
  final String accountId;

  /// Nhãn tài khoản sandbox (ví dụ `Dev`); rỗng khi là tài khoản chính
  final String accountLabel;

  /// Conversation thuộc tài khoản sandbox (không phải tài khoản chính)
  bool get isSandbox => accountId.isNotEmpty;

  factory TrashConversation.fromJson(Map<String, dynamic> json) {
    return TrashConversation(
      id: '${json['id'] ?? ''}',
      title: '${json['title'] ?? ''}',
      projectName: '${json['projectName'] ?? ''}',
      projectPath: '${json['projectPath'] ?? ''}',
      source: '${json['source'] ?? ''}',
      hiddenAt: '${json['hiddenAt'] ?? ''}',
      accountId: '${json['accountId'] ?? ''}'.trim(),
      accountLabel: '${json['accountLabel'] ?? ''}'.trim(),
    );
  }
}

/// Project đã ẩn (đưa vào thùng rác)
class TrashProject {
  const TrashProject({
    required this.name,
    required this.projectPath,
    required this.sessionCount,
    required this.hiddenAt,
  });

  final String name;
  final String projectPath;
  final int sessionCount;
  final String hiddenAt;

  factory TrashProject.fromJson(Map<String, dynamic> json) {
    final count = json['sessionCount'];
    return TrashProject(
      name: '${json['name'] ?? ''}',
      projectPath: '${json['projectPath'] ?? ''}',
      sessionCount: count is int ? count : int.tryParse('$count') ?? 0,
      hiddenAt: '${json['hiddenAt'] ?? ''}',
    );
  }
}

/// Toàn bộ thùng rác tại một thời điểm (đọc từ máy chủ)
class TrashSnapshot {
  const TrashSnapshot({required this.conversations, required this.projects});

  final List<TrashConversation> conversations;
  final List<TrashProject> projects;

  bool get isEmpty => conversations.isEmpty && projects.isEmpty;
}
