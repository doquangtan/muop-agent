part of '../chat_canvas_view.dart';

extension _CanvasExtRunningModals on _ChatCanvasViewState {
  /// [1] TASK RUNNING PANEL — Mở widget chi tiết sub-agent thống nhất (`SubagentDetailSheet`)
  void _showRunningAgentDetailModal(BuildContext context, SubagentLane lane) {
    unawaited(
      showSubagentDetailSheet(
        context,
        source: SubagentDetailSource.lane(
          lane,
          sessionReader: () => widget.session,
          parentConversationId: widget.session?.id ?? '',
        ),
        serverAddress: widget.serverBaseUrl,
        onInspectFileChange: widget.onInspectFileChange,
        onDownloadFile: widget.onDownloadFile,
      ),
    );
  }

  /// [2] TASK RUNNING PANEL — Mở widget chi tiết Coordinator thống nhất (`SubagentDetailSheet`)
  void _showRunningCoordinatorDetailModal(BuildContext context) {
    final stream = widget.activeStream;
    final session = widget.session;
    final taskPath = (stream != null && stream.projectPath.isNotEmpty)
        ? stream.projectPath
        : (widget.selectedProject?.path.isNotEmpty == true)
        ? widget.selectedProject!.path
        : (session != null && session.projectPath.isNotEmpty)
        ? session.projectPath
        : widget.workspaceRoot;

    unawaited(
      showSubagentDetailSheet(
        context,
        source: SubagentDetailSource.coordinator(
          session: session,
          activeStream: stream,
          sessionReader: () => widget.session,
          selectedModel: widget.selectedModel,
          projectPath: taskPath,
        ),
        serverAddress: widget.serverBaseUrl,
        onStopTurn: widget.onStopTurn,
        onInspectFileChange: widget.onInspectFileChange,
        onDownloadFile: widget.onDownloadFile,
      ),
    );
  }
}
