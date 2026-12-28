import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/features/chat/domain/turn_actions.dart';
import 'package:muop_agent/features/chat/presentation/turn_actions_view.dart';
import 'package:muop_agent/features/subagents/domain/subagent_detail_models.dart';

/// Tab **Actions** của sub-agent: dùng chung [TurnActionsView] thống nhất cho mọi AI model
/// (Claude Code, Antigravity/agy, Codex).
class SubagentActionsTab extends StatelessWidget {
  const SubagentActionsTab({
    super.key,
    required this.detail,
    required this.onTapAction,
    this.baseUrl = '',
    this.onDownloadFile,
    this.scrollController,
  });

  final SubagentDetail detail;
  final ValueChanged<TurnAction> onTapAction;
  final String baseUrl;
  final ValueChanged<String>? onDownloadFile;
  final ScrollController? scrollController;

  @override
  Widget build(BuildContext context) {
    // Loại bỏ bước USER_INPUT đầu tiên (vì đã có tab Prompt đầy đủ riêng), giữ mọi tương tác thực thi.
    final workSteps = [
      for (final s in detail.steps)
        if (s.type != 'USER_INPUT') s,
    ];
    final allActions = buildTurnActions(workSteps);
    final truncationNotice = detail.totalSteps > detail.steps.length
        ? 'Đang hiển thị ${detail.steps.length}/${detail.totalSteps} bước gần nhất'
        : null;
    final emptyMessage = detail.isPlanned
        ? 'Công việc chưa bắt đầu nên chưa có bước thực thi nào.'
        : detail.isRunning
        ? 'Sub-agent đang khởi động và suy luận bước đầu tiên…'
        : 'Chưa ghi nhận hành động nào từ sub-agent này.';

    return TurnActionsView(
      listKey: const Key('subagent-actions-list'),
      actions: allActions,
      baseUrl: baseUrl,
      onTapAction: onTapAction,
      onDownloadFile: onDownloadFile,
      scrollController: scrollController,
      initialNewestFirst: true,
      truncationNotice: truncationNotice,
      emptyMessage: emptyMessage,
    );
  }
}
