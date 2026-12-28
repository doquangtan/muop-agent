import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/features/sessions/domain/session_entities.dart';

extension AgentWorkflowPhaseUi on AgentWorkflowPhase {
  IconData get icon {
    switch (this) {
      case AgentWorkflowPhase.contractDiscovery:
        return Icons.architecture_rounded;
      case AgentWorkflowPhase.parallelExecution:
        return Icons.call_split_rounded;
      case AgentWorkflowPhase.crossVerification:
        return Icons.verified_rounded;
      case AgentWorkflowPhase.completed:
        return Icons.task_alt_rounded;
    }
  }
}

extension AgentStatusUi on AgentStatus {
  IconData get icon {
    switch (this) {
      case AgentStatus.running:
        return Icons.bolt_rounded;
      case AgentStatus.waiting:
        return Icons.hourglass_top_rounded;
      case AgentStatus.completed:
        return Icons.check_circle_rounded;
      case AgentStatus.interrupted:
        return Icons.warning_amber_rounded;
      case AgentStatus.cancelled:
        return Icons.stop_circle_outlined;
      case AgentStatus.blocked:
        return Icons.block_rounded;
      case AgentStatus.error:
        return Icons.error_rounded;
      case AgentStatus.idle:
        return Icons.radio_button_checked_rounded;
    }
  }
}

extension AgentStepUi on AgentStep {
  IconData get icon {
    if (type == 'USER_INPUT') return Icons.person_rounded;
    if (type == 'SYSTEM_MESSAGE') return Icons.hub_rounded;
    if (toolCalls.isNotEmpty) {
      final first = toolCalls.first.name;
      switch (first) {
        case 'read_file':
        case 'Read':
        case 'view_file_outline':
        case 'view_code_item':
        case 'NotebookRead':
          return Icons.menu_book_rounded;
        case 'view_image':
          return Icons.image_outlined;
        case 'write_file':
        case 'Write':
        case 'write_to_file':
          return Icons.note_add_rounded;
        case 'edit_file':
        case 'Edit':
        case 'MultiEdit':
        case 'NotebookEdit':
        case 'apply_patch':
        case 'replace_file_content':
        case 'multi_replace_file_content':
          return Icons.edit_note_rounded;
        case 'run_command':
        case 'Bash':
        case 'shell':
        case 'exec':
        case 'exec_command':
        case 'shell_command':
          return Icons.terminal_rounded;
        case 'invoke_subagent':
        case 'define_subagent':
        case 'Agent':
        case 'Task':
        case 'spawn_agent':
          return Icons.account_tree_rounded;
        case 'send_message':
        case 'send_input':
          return Icons.forward_to_inbox_rounded;
        case 'grep_search':
        case 'Grep':
        case 'Glob':
        case 'find_by_name':
          return Icons.manage_search_rounded;
        case 'web_search':
        case 'search_web':
        case 'WebSearch':
          return Icons.public_rounded;
        default:
          return first.startsWith('mcp__') || first == 'call_mcp_tool'
              ? Icons.extension_outlined
              : Icons.build_circle_rounded;
      }
    }
    if (type == 'GENERIC') return Icons.receipt_long_rounded;
    return Icons.psychology_rounded;
  }
}
