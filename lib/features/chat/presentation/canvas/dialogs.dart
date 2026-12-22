part of '../chat_canvas_view.dart';

extension _CanvasExtDialogs on _ChatCanvasViewState {
  void _handleLinkTap(String url, String label) {
    final cleanUrl = url.trim();
    if (cleanUrl.startsWith('file://')) {
      final path = cleanUrl.replaceFirst('file://', '');
      widget.onInspectFileChange(path, null);
    } else if (cleanUrl.startsWith('http://') ||
        cleanUrl.startsWith('https://')) {
      Clipboard.setData(ClipboardData(text: cleanUrl));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Đã sao chép liên kết: $cleanUrl'),
          duration: const Duration(seconds: 2),
        ),
      );
    } else if (cleanUrl.contains('/') ||
        cleanUrl.endsWith('.apk') ||
        cleanUrl.endsWith('.dart') ||
        cleanUrl.endsWith('.go') ||
        cleanUrl.endsWith('.rs') ||
        cleanUrl.endsWith('.md')) {
      widget.onInspectFileChange(cleanUrl, null);
    } else {
      Clipboard.setData(ClipboardData(text: cleanUrl));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Đã sao chép: $cleanUrl'),
          duration: const Duration(seconds: 1),
        ),
      );
    }
  }

  void _showPlanReview(BuildContext context, PlanArtifactInfo plan) {
    showPlanReviewDialog(
      context: context,
      title: plan.fileName,
      subtitle: plan.summary,
      markdown: plan.content,
      onDecision: (decision, feedback) async {
        switch (decision) {
          case PlanDecision.approve:
            widget.onApprovePlan?.call(plan);
          case PlanDecision.cancel:
            widget.onCancelPlan?.call(plan);
          case PlanDecision.feedback:
            widget.onRejectPlan?.call(plan, feedback);
        }
        return null;
      },
    );
  }

  void _showActionsDialog(BuildContext context, _ChatTurnGroup turn) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final colorScheme = Theme.of(dialogContext).colorScheme;
        final textTheme = Theme.of(dialogContext).textTheme;
        return Dialog(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720, maxHeight: 620),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 12, 8, 4),
                  child: Row(
                    children: [
                      Icon(
                        Icons.build_circle_outlined,
                        size: 18,
                        color: colorScheme.primary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Actions của phản hồi',
                          style: textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close_rounded),
                        onPressed: () => Navigator.of(dialogContext).pop(),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                    child: _TurnActionsSection(
                      actions: turn.actions,
                      initiallyExpanded: true,
                      onTapStep: (step) => _showStepDetailModal(context, step),
                      onDownloadFile: widget.onDownloadFile,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _showFilesChangedDialog(BuildContext context, _ChatTurnGroup turn) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final colorScheme = Theme.of(dialogContext).colorScheme;
        final textTheme = Theme.of(dialogContext).textTheme;
        final isMobile = MediaQuery.sizeOf(dialogContext).width < 760;
        return Dialog(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720, maxHeight: 620),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 12, 8, 4),
                  child: Row(
                    children: [
                      Icon(
                        Icons.description_outlined,
                        size: 18,
                        color: colorScheme.primary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Tệp thay đổi',
                          style: textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close_rounded),
                        onPressed: () => Navigator.of(dialogContext).pop(),
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                    child: _GroupedFilesChangedCard(
                      groupedFiles: turn.groupedFiles,
                      isMobile: isMobile,
                      onInspectFileChange: widget.onInspectFileChange,
                      onDownloadFile: widget.onDownloadFile,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _showStepDetailModal(BuildContext context, AgentStep step) {
    unawaited(
      showAgentStepDetailSheet(
        context,
        step,
        onInspectFileChange: widget.onInspectFileChange,
      ),
    );
  }
}
