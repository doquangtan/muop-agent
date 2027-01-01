import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/chat/domain/checklist_steps.dart';
import 'package:muop_agent/features/chat/domain/model_groups.dart';
import 'package:muop_agent/features/chat/domain/turn_actions.dart';
import 'package:muop_agent/features/sessions/domain/session_entities.dart';
import 'package:muop_agent/features/sessions/presentation/agent_presentation.dart';
import 'package:muop_agent/features/subagents/domain/subagent_model_parser.dart';

/// Mô tả hiển thị thống nhất cho một [TurnAction] từ mọi provider (Claude, Agy, Codex, opencode).
class TurnActionPresentation {
  const TurnActionPresentation({
    required this.icon,
    required this.accentColor,
    required this.verb,
    required this.title,
    this.subtitle = '',
    this.resultBrief = '',
    this.downloadablePath,
    this.imageUrls = const [],
    this.monospaceTitle = false,
    this.italicTitle = false,
    this.statusLabel,
    this.statusColor,
  });

  final IconData icon;
  final Color accentColor;
  final String verb;
  final String title;
  final String subtitle;
  final String resultBrief;
  final String? downloadablePath;
  final List<String> imageUrls;
  final bool monospaceTitle;
  final bool italicTitle;
  final String? statusLabel;
  final Color? statusColor;
}

/// Nhãn model đại diện của một lượt hoặc danh sách action (ví dụ `Claude · Sonnet 5.5`).
String? resolveTurnModelLabel(Iterable<AgentStep> steps) {
  for (final step in steps) {
    if (step.model.trim().isEmpty) continue;
    if (step.provider == kOpencodeProvider || isOpencodeModelId(step.model)) {
      final display = formatModelDisplay(
        step.model,
        explicitEffort: step.modelEffort,
        provider: kOpencodeProvider,
      );
      if (display.isNotEmpty) return 'opencode · $display';
      continue;
    }
    final info = parseSubagentModelInfo(
      rawModel: step.model,
      explicitEffort: step.modelEffort,
      fallbackProvider: step.provider,
    );
    if (!info.hasModel) continue;
    return [
      if (info.providerLabel.isNotEmpty) '${info.providerLabel} · ',
      info.displayModel,
      if (info.hasEffort) ' (${ModelGroup.effortLabel(info.effortKey)})',
    ].join();
  }
  return null;
}

/// Chuẩn hóa hiển thị một [TurnAction] thống nhất cho Claude Code, Antigravity (agy) và Codex.
TurnActionPresentation describeTurnAction(
  BuildContext context,
  TurnAction action,
) {
  final scheme = Theme.of(context).colorScheme;
  final status = context.status;
  final statusBadge = _abnormalStatusBadge(action, scheme, status);

  switch (action.kind) {
    case TurnActionKind.tool:
      final tc = action.toolCall!;
      final isAgyResultHidden =
          action.resultStep != null ||
          action.step.provider == 'agy' ||
          tc.toolUseId.startsWith('agy:');
      final brief = isAgyResultHidden ? '' : tc.resultBrief.trim();
      final path = toolTargetPath(tc);
      final basename = path.isNotEmpty ? _basename(path) : '';
      final parentDir = path.isNotEmpty && path.contains('/')
          ? shortParentDir(path)
          : '';
      final downloadable = path.startsWith('/') ? path : null;
      final images = _resolveToolImages(action, tc);
      final cleanedSummary = _stripToolPrefix(tc.summaryLabel, tc.name);

      // Công cụ MCP (cả agy `call_mcp_tool` và Claude/Codex `mcp__server__tool`).
      if (tc.name == 'call_mcp_tool' || tc.name.startsWith('mcp__')) {
        final mcp = _parseMcpTool(tc, cleanedSummary);
        return TurnActionPresentation(
          icon: Icons.extension_outlined,
          accentColor: scheme.tertiary,
          verb: 'MCP',
          title: mcp.toolName,
          subtitle: mcp.serverName,
          resultBrief: brief,
          downloadablePath: downloadable,
          imageUrls: images,
          monospaceTitle: true,
          statusLabel: statusBadge?.label,
          statusColor: statusBadge?.color,
        );
      }

      switch (tc.name) {
        case 'view_image':
          return TurnActionPresentation(
            icon: Icons.image_outlined,
            accentColor: scheme.primary,
            verb: 'Xem ảnh',
            title: basename.isNotEmpty ? basename : cleanedSummary,
            subtitle: parentDir,
            resultBrief: brief,
            downloadablePath: downloadable,
            imageUrls: images,
            monospaceTitle: true,
            statusLabel: statusBadge?.label,
            statusColor: statusBadge?.color,
          );
        case 'read_file':
        case 'Read':
        case 'read':
        case 'view_file_outline':
        case 'view_code_item':
        case 'NotebookRead':
          final isImg = path.isNotEmpty && isImageFilePath(path);
          final range = _readLineRange(tc.args);
          final sub = [
            if (parentDir.isNotEmpty) parentDir,
            if (range.isNotEmpty) range,
          ].join(' · ');
          return TurnActionPresentation(
            icon: isImg
                ? Icons.image_outlined
                : Icons.description_outlined,
            accentColor: scheme.primary,
            verb: isImg ? 'Xem ảnh' : 'Đọc tệp',
            title: basename.isNotEmpty ? basename : cleanedSummary,
            subtitle: sub,
            resultBrief: brief,
            downloadablePath: downloadable,
            imageUrls: images,
            monospaceTitle: true,
            statusLabel: statusBadge?.label,
            statusColor: statusBadge?.color,
          );
        case 'edit_file':
        case 'Edit':
        case 'edit':
        case 'MultiEdit':
        case 'multiedit':
        case 'NotebookEdit':
        case 'notebookedit':
        case 'patch':
        case 'apply_patch':
        case 'replace_file_content':
        case 'multi_replace_file_content':
          final title = tc.name == 'apply_patch' && cleanedSummary.isNotEmpty
              ? cleanedSummary
              : (basename.isNotEmpty ? basename : cleanedSummary);
          return TurnActionPresentation(
            icon: Icons.edit_note_rounded,
            accentColor: status.warning,
            verb: 'Sửa tệp',
            title: title,
            subtitle: parentDir,
            resultBrief: brief,
            downloadablePath: downloadable,
            imageUrls: images,
            monospaceTitle: true,
            statusLabel: statusBadge?.label,
            statusColor: statusBadge?.color,
          );
        case 'write_file':
        case 'Write':
        case 'write':
        case 'write_to_file':
          return TurnActionPresentation(
            icon: Icons.note_add_outlined,
            accentColor: status.success,
            verb: 'Tạo tệp',
            title: basename.isNotEmpty ? basename : cleanedSummary,
            subtitle: parentDir,
            resultBrief: brief,
            downloadablePath: downloadable,
            imageUrls: images,
            monospaceTitle: true,
            statusLabel: statusBadge?.label,
            statusColor: statusBadge?.color,
          );
        case 'run_command':
        case 'Bash':
        case 'bash':
        case 'shell':
        case 'exec':
        case 'exec_command':
        case 'shell_command':
        case 'command_status':
        case 'send_command_input':
          final cmd = _firstNonEmpty(tc.args, const [
            'CommandLine',
            'command',
            'cmd',
            'Input',
          ]);
          final desc = _firstNonEmpty(tc.args, const [
            'description',
            'toolSummary',
          ]);
          final title = cmd.isNotEmpty ? cmd : cleanedSummary;
          final sub = desc.isNotEmpty && desc != title ? desc : '';
          return TurnActionPresentation(
            icon: Icons.terminal_rounded,
            accentColor: scheme.secondary,
            verb: 'Chạy lệnh',
            title: title,
            subtitle: sub,
            resultBrief: brief,
            downloadablePath: downloadable,
            imageUrls: images,
            monospaceTitle: true,
            statusLabel: statusBadge?.label,
            statusColor: statusBadge?.color,
          );
        case 'grep_search':
        case 'Grep':
        case 'grep':
        case 'Glob':
        case 'glob':
        case 'find':
        case 'find_by_name':
        case 'list_dir':
        case 'list':
        case 'LS':
          final query = _firstNonEmpty(tc.args, const [
            'Query',
            'pattern',
            'Pattern',
            'SearchPath',
            'DirectoryPath',
          ]);
          final scope = _firstNonEmpty(tc.args, const [
            'SearchPath',
            'DirectoryPath',
            'path',
          ]);
          final sub = scope.isNotEmpty && scope != query
              ? (scope.contains('/') ? shortParentDir('$scope/x') : scope)
              : '';
          return TurnActionPresentation(
            icon: Icons.search_rounded,
            accentColor: scheme.primary,
            verb: tc.name == 'list_dir' || tc.name == 'LS' || tc.name == 'list'
                ? 'Duyệt thư mục'
                : 'Tìm kiếm',
            title: query.isNotEmpty ? query : cleanedSummary,
            subtitle: sub,
            resultBrief: brief,
            downloadablePath: downloadable,
            imageUrls: images,
            monospaceTitle: true,
            statusLabel: statusBadge?.label,
            statusColor: statusBadge?.color,
          );
        case 'web_search':
        case 'search_web':
        case 'WebSearch':
        case 'websearch':
          final q = _firstNonEmpty(tc.args, const ['query', 'Query']);
          return TurnActionPresentation(
            icon: Icons.public_rounded,
            accentColor: scheme.primary,
            verb: 'Tìm web',
            title: q.isNotEmpty ? q : cleanedSummary,
            resultBrief: brief,
            imageUrls: images,
            statusLabel: statusBadge?.label,
            statusColor: statusBadge?.color,
          );
        case 'WebFetch':
        case 'webfetch':
        case 'read_url_content':
          final url = _firstNonEmpty(tc.args, const ['url', 'Url']);
          return TurnActionPresentation(
            icon: Icons.language_rounded,
            accentColor: scheme.primary,
            verb: 'Đọc web',
            title: url.isNotEmpty ? url : cleanedSummary,
            resultBrief: brief,
            imageUrls: images,
            monospaceTitle: true,
            statusLabel: statusBadge?.label,
            statusColor: statusBadge?.color,
          );
        case 'invoke_subagent':
        case 'define_subagent':
        case 'manage_subagents':
        case 'send_message':
        case 'Agent':
        case 'Task':
        case 'spawn_agent':
        case 'send_input':
        case 'wait':
        case 'close_agent':
          final target = _firstNonEmpty(tc.args, const [
            'Role',
            'description',
            'TypeName',
            'subagent_type',
            'Name',
            'Recipient',
            'Action',
          ]);
          return TurnActionPresentation(
            icon: Icons.call_split_rounded,
            accentColor: scheme.tertiary,
            verb: 'Sub-agent',
            title: target.isNotEmpty ? target : cleanedSummary,
            resultBrief: brief,
            imageUrls: images,
            statusLabel: statusBadge?.label,
            statusColor: statusBadge?.color,
          );
        case 'update_steps':
        case 'TodoWrite':
        case 'update_plan':
          final parsed = parseSnapshotChecklist(tc);
          final title = (parsed != null && parsed.isNotEmpty)
              ? '${parsed.where((e) => e.isDone).length}/${parsed.length} bước hoàn tất'
              : (cleanedSummary.isNotEmpty ? cleanedSummary : 'Cập nhật bước');
          return TurnActionPresentation(
            icon: Icons.checklist_rounded,
            accentColor: scheme.primary,
            verb: 'Checklist',
            title: title,
            resultBrief: brief,
            imageUrls: images,
            statusLabel: statusBadge?.label,
            statusColor: statusBadge?.color,
          );
        case 'TaskCreate':
          final subject = _firstNonEmpty(tc.args, const ['subject', 'title']);
          return TurnActionPresentation(
            icon: Icons.add_task_rounded,
            accentColor: status.success,
            verb: 'Tạo việc',
            title: subject.isNotEmpty ? subject : cleanedSummary,
            resultBrief: brief,
            imageUrls: images,
            statusLabel: statusBadge?.label,
            statusColor: statusBadge?.color,
          );
        case 'TaskUpdate':
          final taskId = '${tc.args['taskId'] ?? ''}'.trim();
          final nextStatus = '${tc.args['status'] ?? ''}'.trim();
          final title = taskId.isNotEmpty
              ? (nextStatus.isNotEmpty ? '#$taskId → $nextStatus' : '#$taskId')
              : cleanedSummary;
          return TurnActionPresentation(
            icon: Icons.task_alt_rounded,
            accentColor: scheme.primary,
            verb: 'Công việc',
            title: title,
            resultBrief: brief,
            imageUrls: images,
            monospaceTitle: true,
            statusLabel: statusBadge?.label,
            statusColor: statusBadge?.color,
          );
        case 'TaskList':
        case 'TaskGet':
        case 'TaskOutput':
        case 'TaskStop':
          return TurnActionPresentation(
            icon: Icons.checklist_rounded,
            accentColor: scheme.primary,
            verb: 'Công việc',
            title: cleanedSummary.isNotEmpty ? cleanedSummary : tc.name,
            resultBrief: brief,
            imageUrls: images,
            monospaceTitle: true,
            statusLabel: statusBadge?.label,
            statusColor: statusBadge?.color,
          );
        case 'ask_question':
        case 'AskUserQuestion':
        case 'question':
        case 'request_user_input':
          return TurnActionPresentation(
            icon: Icons.help_outline_rounded,
            accentColor: scheme.tertiary,
            verb: 'Hỏi ý kiến',
            title: cleanedSummary.isNotEmpty
                ? cleanedSummary
                : 'Đặt câu hỏi cho người dùng',
            resultBrief: brief,
            imageUrls: images,
            statusLabel: statusBadge?.label,
            statusColor: statusBadge?.color,
          );
        case 'ExitPlanMode':
        case 'EnterPlanMode':
          return TurnActionPresentation(
            icon: Icons.assignment_outlined,
            accentColor: scheme.primary,
            verb: 'Kế hoạch',
            title: tc.name == 'ExitPlanMode'
                ? 'Trình bày kế hoạch để duyệt'
                : 'Bắt đầu chế độ lập kế hoạch',
            resultBrief: brief,
            imageUrls: images,
            statusLabel: statusBadge?.label,
            statusColor: statusBadge?.color,
          );
        case 'Skill':
        case 'ToolSearch':
          final target = _firstNonEmpty(tc.args, const ['skill', 'query']);
          return TurnActionPresentation(
            icon: Icons.auto_awesome_outlined,
            accentColor: scheme.tertiary,
            verb: tc.name == 'Skill' ? 'Skill' : 'Nạp công cụ',
            title: target.isNotEmpty ? target : cleanedSummary,
            resultBrief: brief,
            imageUrls: images,
            monospaceTitle: true,
            statusLabel: statusBadge?.label,
            statusColor: statusBadge?.color,
          );
        default:
          return TurnActionPresentation(
            icon: Icons.build_circle_outlined,
            accentColor: scheme.tertiary,
            verb: tc.name,
            title: cleanedSummary.isNotEmpty ? cleanedSummary : tc.name,
            subtitle: parentDir,
            resultBrief: brief,
            downloadablePath: downloadable,
            imageUrls: images,
            monospaceTitle: true,
            statusLabel: statusBadge?.label,
            statusColor: statusBadge?.color,
          );
      }
    case TurnActionKind.thinking:
      return TurnActionPresentation(
        icon: Icons.psychology_alt_rounded,
        accentColor: scheme.tertiary,
        verb: 'Suy luận',
        title: action.step.thinking.trim(),
        italicTitle: true,
        statusLabel: statusBadge?.label,
        statusColor: statusBadge?.color,
      );
    case TurnActionKind.text:
      return TurnActionPresentation(
        icon: Icons.chat_bubble_outline_rounded,
        accentColor: status.success,
        verb: 'Phản hồi',
        title: action.step.content.trim(),
        statusLabel: statusBadge?.label,
        statusColor: statusBadge?.color,
      );
    case TurnActionKind.system:
      return TurnActionPresentation(
        icon: Icons.hub_rounded,
        accentColor: scheme.secondary,
        verb: 'Hệ thống',
        title: action.step.content.trim(),
        statusLabel: statusBadge?.label,
        statusColor: statusBadge?.color,
      );
    case TurnActionKind.other:
      final title = action.step.vietnameseTitle.trim().isNotEmpty
          ? action.step.vietnameseTitle.trim()
          : (action.step.vietnameseDetail.trim().isNotEmpty
                ? action.step.vietnameseDetail.trim()
                : action.step.type);
      return TurnActionPresentation(
        icon: action.step.icon,
        accentColor: scheme.onSurfaceVariant,
        verb: 'Bước',
        title: title,
        statusLabel: statusBadge?.label,
        statusColor: statusBadge?.color,
      );
  }
}

({String label, Color color})? _abnormalStatusBadge(
  TurnAction action,
  ColorScheme scheme,
  AppStatusColors status,
) {
  final raw = (action.resultStep?.status ?? action.step.status).toUpperCase();
  if (raw == 'ERROR' || raw == 'FAILED') {
    return (label: 'Lỗi', color: scheme.error);
  }
  if (raw == 'CANCELED' || raw == 'CANCELLED') {
    return (label: 'Đã hủy', color: status.warning);
  }
  if (raw == 'RUNNING') {
    return (label: 'Đang chạy', color: scheme.primary);
  }
  return null;
}

List<String> _resolveToolImages(TurnAction action, ToolCallInfo call) {
  if (call.imageUrls.isNotEmpty) return call.imageUrls;
  if (action.step.imageUrls.isNotEmpty) return action.step.imageUrls;
  final fallback = toolImageUrl(call);
  return fallback == null ? const [] : [fallback];
}

({String toolName, String serverName}) _parseMcpTool(
  ToolCallInfo tc,
  String cleanedSummary,
) {
  if (tc.name == 'call_mcp_tool') {
    final toolName = '${tc.args['ToolName'] ?? ''}'.trim();
    final serverName = '${tc.args['ServerName'] ?? ''}'.trim();
    return (
      toolName: toolName.isNotEmpty
          ? toolName
          : (cleanedSummary.isNotEmpty ? cleanedSummary : tc.name),
      serverName: serverName,
    );
  }
  // Claude / Codex: mcp__<server>__<tool>
  final rest = tc.name.substring('mcp__'.length);
  final sep = rest.indexOf('__');
  if (sep > 0 && sep + 2 < rest.length) {
    return (
      toolName: rest.substring(sep + 2),
      serverName: rest.substring(0, sep),
    );
  }
  return (
    toolName: cleanedSummary.isNotEmpty ? cleanedSummary : rest,
    serverName: '',
  );
}

String _stripToolPrefix(String summaryLabel, String toolName) {
  final trimmed = summaryLabel.trim();
  if (trimmed.isEmpty || toolName.isEmpty) return trimmed;
  for (final sep in const [': ', ' — ', ' - ']) {
    final prefix = '$toolName$sep';
    if (trimmed.startsWith(prefix)) {
      return trimmed.substring(prefix.length).trim();
    }
  }
  return trimmed;
}

String _firstNonEmpty(Map<String, dynamic> args, List<String> keys) {
  for (final key in keys) {
    final value = args[key];
    if (value == null) continue;
    final text = '$value'.trim();
    if (text.isNotEmpty) return text;
  }
  return '';
}

String _basename(String path) {
  final normalized = path.replaceAll('\\', '/');
  final parts = normalized.split('/').where((p) => p.isNotEmpty).toList();
  return parts.isEmpty ? path : parts.last;
}

String _readLineRange(Map<String, dynamic> args) {
  final start = args['StartLine'] ?? args['offset'];
  final end = args['EndLine'];
  final limit = args['limit'];
  if (start != null && end != null) return 'L$start–$end';
  if (start != null && limit != null) return 'L$start (+$limit)';
  if (start != null) return 'L$start';
  return '';
}
