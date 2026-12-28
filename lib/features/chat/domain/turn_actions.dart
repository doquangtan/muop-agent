import '../../sessions/domain/session_entities.dart';

/// Loại mục trong danh sách actions của một lượt AI.
enum TurnActionKind { thinking, text, tool, system, other }

/// Một mục trong danh sách actions: một phần tương tác của model, thuộc bước [step].
/// Mỗi tool call là một mục riêng; [toolCall] chỉ có với [TurnActionKind.tool].
class TurnAction {
  const TurnAction({
    required this.kind,
    required this.step,
    this.toolCall,
    this.resultStep,
  });

  final TurnActionKind kind;
  final AgentStep step;
  final ToolCallInfo? toolCall;
  final AgentStep? resultStep;
}

/// Chỉ lệnh gọi tạo action. Kết quả agy luôn ở lại transcript, kể cả khi trang
/// hiện tại thiếu lệnh hoặc có nhiều ứng viên nên chưa thể ghép an toàn.
List<TurnAction> buildTurnActions(Iterable<AgentStep> steps) {
  final list = steps.map(_normalizeLegacyResult).toList(growable: false);
  final calls = <String>{};
  final results = <String, AgentStep>{};
  final ambiguous = <String>{};
  for (final step in list) {
    for (final (index, call) in step.toolCalls.indexed) {
      final id = _callKey(step, index, call);
      if (id.isNotEmpty && !calls.add(id)) ambiguous.add(id);
    }
    final id = step.agyResult?.toolUseId ?? '';
    if (id.isEmpty || step.type != 'GENERIC') continue;
    if (results.containsKey(id)) ambiguous.add(id);
    results[id] = step;
  }
  results.removeWhere((id, _) => !calls.contains(id) || ambiguous.contains(id));

  final actions = <TurnAction>[];
  for (final step in list) {
    if (step.agyResult != null && step.type == 'GENERIC') continue;
    final before = actions.length;
    if (step.thinking.trim().isNotEmpty) {
      actions.add(TurnAction(kind: TurnActionKind.thinking, step: step));
    }
    final isSystem = step.type == 'SYSTEM_MESSAGE' || step.type == 'PM_EVENT';
    if (step.content.trim().isNotEmpty) {
      actions.add(
        TurnAction(
          kind: isSystem ? TurnActionKind.system : TurnActionKind.text,
          step: step,
        ),
      );
    }
    for (final (index, call) in step.toolCalls.indexed) {
      actions.add(
        TurnAction(
          kind: TurnActionKind.tool,
          step: step,
          toolCall: call,
          resultStep: results[_callKey(step, index, call)],
        ),
      );
    }
    if (actions.length == before) {
      // Claude có thể ghi khối thinking chỉ có chữ ký. Giữ bước để tính
      // token cho cả phản hồi, nhưng không mở một bảng chi tiết trống.
      final emptyClaudeBlock =
          step.type == 'PLANNER_RESPONSE' &&
          step.status == 'DONE' &&
          (step.provider == 'claude-cli' ||
              (step.provider.isEmpty && step.model.startsWith('claude-')));
      if (emptyClaudeBlock) continue;
      actions.add(TurnAction(kind: TurnActionKind.other, step: step));
    }
  }
  return actions;
}

extension AgyActionDisplay on AgentStep {
  String get agyDuration {
    final value = agyResult?.duration ?? '';
    if (value.isNotEmpty) return value;
    final elapsed = agyResult?.completedAt?.difference(createdAt);
    if (elapsed == null || elapsed.isNegative) return '';
    if (elapsed.inSeconds < 60) return '${elapsed.inSeconds}s';
    return '${elapsed.inMinutes}m ${elapsed.inSeconds % 60}s';
  }

  String get agyResultLabel => [
    'Kết quả #$stepIndex',
    if (status == 'ERROR' || status == 'FAILED') 'Lỗi',
    if (status == 'CANCELED' || status == 'CANCELLED') 'Đã hủy',
    if (status == 'RUNNING') 'Đang chạy',
  ].join(' · ');
}

// Chỉ bản cũ chưa có toolUseId mới dùng quy tắc N + vị trí tool của agy.
// Không tự ghép lại kết quả mà server mới đã đánh dấu thiếu liên kết.
String _callKey(AgentStep step, int index, ToolCallInfo call) {
  if (call.toolUseId.isNotEmpty) return call.toolUseId;
  if (step.type != 'PLANNER_RESPONSE' ||
      (step.provider.isNotEmpty && step.provider != 'agy')) {
    return '';
  }
  return 'legacy-agy:${step.stepIndex + index + 1}';
}

/// Tương thích bản ghi từ máy chủ cũ. Server mới đã tách thời gian nên không cắt lần hai.
AgentStep _normalizeLegacyResult(AgentStep step) {
  if (step.agyResult != null ||
      step.type != 'GENERIC' ||
      step.source != 'MODEL' ||
      !step.content.startsWith('Created At:')) {
    return step;
  }
  final lines = step.content.split('\n');
  final start = DateTime.tryParse(
    lines.first.substring('Created At:'.length).trim(),
  );
  if (start == null) return step;
  var i = 0;
  DateTime? end;
  var duration = '';
  while (i < lines.length && lines[i] == lines.first) {
    i++;
    if (i < lines.length && lines[i].startsWith('Completed At:')) {
      end = DateTime.tryParse(
        lines[i].substring('Completed At:'.length).trim(),
      );
      if (end != null) i++;
    }
    if (i < lines.length && lines[i].startsWith('Duration:')) {
      final value = lines[i].substring('Duration:'.length).trim();
      if (!RegExp(r'^[0-9].*s$').hasMatch(value)) break;
      duration = value;
      i++;
    }
  }
  return step.copyWith(
    content: lines.skip(i).join('\n').trim(),
    createdAt: start,
    agyResult: AgyToolResult(
      toolUseId: 'legacy-agy:${step.stepIndex}',
      completedAt: end,
      duration: duration,
    ),
  );
}

/// Đường dẫn tệp ảnh mà server cho phép đọc qua `/api/chat/attachment` (png, jpg, jpeg, webp).
bool isImageFilePath(String path) {
  final dot = path.lastIndexOf('.');
  if (dot < 0) return false;
  const exts = {'png', 'jpg', 'jpeg', 'webp'};
  return exts.contains(path.substring(dot + 1).toLowerCase());
}

/// Đường dẫn tệp mục tiêu của một lời gọi công cụ trên cả 3 provider (agy, Claude, Codex).
String toolTargetPath(ToolCallInfo call) {
  final raw =
      call.targetPath ??
      call.args['Path'] ??
      call.args['file_path'] ??
      call.args['path'] ??
      call.args['notebook_path'] ??
      call.args['image_path'] ??
      '';
  return '$raw'.trim();
}

/// URL ảnh suy ra từ đường dẫn đích của công cụ (khi transcript chưa đính kèm `imageUrls`).
String? toolImageUrl(ToolCallInfo call) {
  final raw = call.targetPath ?? call.args['image_url'] ?? call.args['path'];
  if (raw is! String || raw.isEmpty) return null;
  if (raw.startsWith('/api/chat/attachment?')) return raw;
  final uri = Uri.tryParse(raw);
  if (uri == null || (uri.hasScheme && uri.scheme != 'file')) return null;
  final file = uri.scheme == 'file' ? '/${uri.pathSegments.join('/')}' : raw;
  if (!isImageFilePath(file)) return null;
  return '/api/chat/attachment?path=${Uri.encodeQueryComponent(file)}';
}

/// Thư mục cha của một đường dẫn, rút gọn còn tối đa [maxSegments] đoạn cuối (ví dụ `…/lib/features/x`).
String shortParentDir(String path, {int maxSegments = 3}) {
  final parts = path.split('/').where((p) => p.isNotEmpty).toList();
  if (parts.length <= 1) return '/';
  final dirs = parts.sublist(0, parts.length - 1);
  if (dirs.length <= maxSegments) return '/${dirs.join('/')}';
  return '…/${dirs.sublist(dirs.length - maxSegments).join('/')}';
}

/// Nhãn chip/tiêu đề: "1 action", "3 actions".
String turnActionsLabel(int count) =>
    '$count ${count == 1 ? 'action' : 'actions'}';
