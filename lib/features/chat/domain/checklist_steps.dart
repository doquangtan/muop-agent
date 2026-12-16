import 'dart:convert';

import 'package:muop_agent/features/sessions/domain/session_entities.dart';

/// Tên tool cập nhật checklist toàn phần của `agy` (`update_steps`) và `claude-cli` (`TodoWrite`).
bool isUpdateStepsTool(String name) => name == 'update_steps';
bool isTodoWriteTool(String name) => name == 'TodoWrite';
bool isTaskChecklistTool(String name) =>
    name == 'TaskCreate' || name == 'TaskUpdate';
bool isChecklistTool(String name) =>
    isUpdateStepsTool(name) ||
    isTodoWriteTool(name) ||
    isTaskChecklistTool(name);

/// Trạng thái của một bước trong checklist (`update_steps`, `TodoWrite`, `TaskCreate`/`TaskUpdate`).
enum ChecklistStepStatus {
  pending,
  inProgress,
  done,
  skipped,
  failed;

  static ChecklistStepStatus parse(Object? raw) {
    final normalized = (raw ?? '').toString().trim().toLowerCase();
    switch (normalized) {
      case 'done':
      case 'completed':
        return ChecklistStepStatus.done;
      case 'in_progress':
      case 'inprogress':
      case 'running':
        return ChecklistStepStatus.inProgress;
      case 'skipped':
        return ChecklistStepStatus.skipped;
      case 'failed':
      case 'error':
        return ChecklistStepStatus.failed;
      case 'pending':
      default:
        return ChecklistStepStatus.pending;
    }
  }
}

/// Một mục trong bảng checklist từ `update_steps`, `TodoWrite` hoặc `TaskCreate`/`TaskUpdate`.
class ChecklistStepItem {
  const ChecklistStepItem({
    required this.title,
    required this.status,
    this.activeForm = '',
  });

  final String title;
  final ChecklistStepStatus status;
  final String activeForm;

  bool get isDone => status == ChecklistStepStatus.done;
  bool get isInProgress => status == ChecklistStepStatus.inProgress;
  bool get isFailed => status == ChecklistStepStatus.failed;
  bool get isSkipped => status == ChecklistStepStatus.skipped;
  bool get isPending => status == ChecklistStepStatus.pending;
}

/// Đọc danh sách bước từ tham số của tool `update_steps`.
///
/// Server lưu tham số `steps` dưới dạng chuỗi JSON (hoặc mảng trực tiếp trong test),
/// trả về `null` nếu dữ liệu không phải mảng hợp lệ.
List<ChecklistStepItem>? parseUpdateSteps(Map<String, dynamic> args) {
  final raw = args['steps'];
  final decoded = raw is String ? _tryDecode(raw) : raw;
  if (decoded is! List) return null;
  final out = <ChecklistStepItem>[];
  for (final item in decoded) {
    if (item is! Map) continue;
    final title = (item['title'] ?? '').toString().trim();
    if (title.isEmpty) continue;
    out.add(
      ChecklistStepItem(
        title: title,
        status: ChecklistStepStatus.parse(item['status']),
      ),
    );
  }
  return out;
}

/// Đọc danh sách bước từ tham số `todos` của tool `TodoWrite` (Claude Code CLI).
List<ChecklistStepItem>? parseTodoWrite(Map<String, dynamic> args) {
  final raw = args['todos'];
  final decoded = raw is String ? _tryDecode(raw) : raw;
  if (decoded is! List) return null;
  final out = <ChecklistStepItem>[];
  for (final item in decoded) {
    if (item is! Map) continue;
    final title = (item['content'] ?? item['title'] ?? '').toString().trim();
    if (title.isEmpty) continue;
    final activeForm = (item['activeForm'] ?? '').toString().trim();
    out.add(
      ChecklistStepItem(
        title: title,
        status: ChecklistStepStatus.parse(item['status']),
        activeForm: activeForm,
      ),
    );
  }
  return out;
}

/// Đọc snapshot checklist từ một tool call (`update_steps` hoặc `TodoWrite`).
List<ChecklistStepItem>? parseSnapshotChecklist(ToolCallInfo tc) {
  if (isUpdateStepsTool(tc.name)) return parseUpdateSteps(tc.args);
  if (isTodoWriteTool(tc.name)) return parseTodoWrite(tc.args);
  return null;
}

final RegExp _createdTaskIdRegex = RegExp(r'Task\s+#([^\s:]+)\s+created');

/// Trích danh sách bước mới nhất trong các bước của một lượt AI.
///
/// Hỗ trợ cả 3 cơ chế:
/// - `update_steps` (`agy`) và `TodoWrite` (`claude-cli`): lấy bản snapshot mới nhất.
/// - `TaskCreate` / `TaskUpdate` (`claude-cli`, server bật `CLAUDE_CODE_ENABLE_TODO_TOOLS=1`):
///   cộng dồn tuần tự theo thứ tự thực thi trong lượt.
List<ChecklistStepItem> extractLatestChecklistSteps(
  List<AgentStep> agentSteps,
) {
  for (var i = agentSteps.length - 1; i >= 0; i--) {
    final calls = agentSteps[i].toolCalls;
    for (var j = calls.length - 1; j >= 0; j--) {
      final parsed = parseSnapshotChecklist(calls[j]);
      if (parsed != null) return parsed;
    }
  }

  final tasks = <_MutableTask>[];
  var nextAutoId = 1;
  for (final step in agentSteps) {
    for (final tc in step.toolCalls) {
      if (tc.name == 'TaskCreate') {
        final subject = (tc.args['subject'] ?? tc.args['description'] ?? '')
            .toString()
            .trim();
        if (subject.isEmpty) continue;
        final activeForm = (tc.args['activeForm'] ?? '').toString().trim();
        final match = _createdTaskIdRegex.firstMatch(tc.resultBrief);
        final id = match != null ? match.group(1)! : '${nextAutoId++}';
        final existingIdx = tasks.indexWhere((t) => t.id == id);
        if (existingIdx >= 0) {
          tasks[existingIdx] = _MutableTask(
            id: id,
            title: subject,
            activeForm: activeForm,
            status: ChecklistStepStatus.pending,
          );
        } else {
          tasks.add(
            _MutableTask(
              id: id,
              title: subject,
              activeForm: activeForm,
              status: ChecklistStepStatus.pending,
            ),
          );
        }
      } else if (tc.name == 'TaskUpdate') {
        final id = (tc.args['taskId'] ?? '').toString().trim();
        if (id.isEmpty) continue;
        final rawStatus = tc.args['status']?.toString().trim().toLowerCase();
        final idx = tasks.indexWhere((t) => t.id == id);
        if (idx < 0) continue;
        if (rawStatus == 'deleted') {
          tasks.removeAt(idx);
          continue;
        }
        final subject = (tc.args['subject'] ?? '').toString().trim();
        if (subject.isNotEmpty) {
          tasks[idx].title = subject;
        }
        final activeForm = (tc.args['activeForm'] ?? '').toString().trim();
        if (activeForm.isNotEmpty) {
          tasks[idx].activeForm = activeForm;
        }
        if (rawStatus != null && rawStatus.isNotEmpty) {
          tasks[idx].status = ChecklistStepStatus.parse(rawStatus);
        }
      }
    }
  }

  if (tasks.isEmpty) return const [];
  return [
    for (final t in tasks)
      ChecklistStepItem(
        title: t.title,
        status: t.status,
        activeForm: t.activeForm,
      ),
  ];
}

class _MutableTask {
  _MutableTask({
    required this.id,
    required this.title,
    required this.activeForm,
    required this.status,
  });

  final String id;
  String title;
  String activeForm;
  ChecklistStepStatus status;
}

Object? _tryDecode(String text) {
  try {
    return jsonDecode(text);
  } catch (_) {
    return null;
  }
}
