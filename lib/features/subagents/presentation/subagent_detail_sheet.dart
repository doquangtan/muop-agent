import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/features/server_files/presentation/server_file_browser_sheet.dart';
import 'package:muop_agent/features/subagents/data/subagent_repository.dart';
import 'package:muop_agent/features/subagents/domain/subagent_detail_models.dart';
import 'package:muop_agent/features/subagents/presentation/subagent_detail_view.dart';

/// Điểm mở duy nhất cho giao diện chi tiết sub-agent trên toàn bộ ứng dụng.
/// - Màn hình rộng (`width >= 840`): hiển thị dạng modal kính căn giữa rộng rãi (`maxWidth: 800`, cao `88%`).
/// - Màn hình hẹp / Mobile: hiển thị dạng `DraggableScrollableSheet` mượt mà có drag handle.
Future<void> showSubagentDetailSheet(
  BuildContext context, {
  required SubagentDetailSource source,
  required String serverAddress,
  SubagentRepository repository = const SubagentRepository(),
  void Function(String filePath, GroupedFileChange? change)?
      onInspectFileChange,
  ValueChanged<String>? onDownloadFile,
  bool canEditModel = false,
  List<String> availableModels = const [],
  Future<String?> Function(String newModel)? onChangeModel,
  Future<String?> Function(String taskId)? onCancelTask,
  VoidCallback? onCancelled,
  VoidCallback? onStopTurn,
  Stream<dynamic>? childStream,
  Stream<dynamic>? chatStream,
  Stream<dynamic>? planStream,
  Stream<dynamic>? sessionUpdateStream,
  Stream<void>? connectEvents,
}) {
  final size = MediaQuery.sizeOf(context);
  final scheme = Theme.of(context).colorScheme;
  final isWide = size.width >= 840;

  if (isWide) {
    return showDialog<void>(
      context: context,
      builder: (dialogCtx) {
        return Dialog(
          backgroundColor: scheme.surfaceContainer,
          surfaceTintColor: Colors.transparent,
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 28,
            vertical: 24,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: BorderSide(
              color: scheme.outlineVariant.withValues(alpha: 0.6),
              width: 0.9,
            ),
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: 820,
              maxHeight: size.height * 0.88,
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(20),
              child: SubagentDetailView(
                source: source,
                serverAddress: serverAddress,
                repository: repository,
                onClose: () => Navigator.of(dialogCtx).pop(),
                onInspectFileChange: onInspectFileChange,
                onDownloadFile: onDownloadFile,
                canEditModel: canEditModel,
                availableModels: availableModels,
                onChangeModel: onChangeModel,
                onCancelTask: onCancelTask,
                onCancelled: onCancelled,
                onStopTurn: onStopTurn,
                childStream: childStream,
                chatStream: chatStream,
                planStream: planStream,
                sessionUpdateStream: sessionUpdateStream,
                connectEvents: connectEvents,
              ),
            ),
          ),
        );
      },
    );
  }

  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: scheme.surfaceContainer,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (sheetCtx) {
      return DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.84,
        minChildSize: 0.45,
        maxChildSize: 0.96,
        builder: (_, scrollController) {
          return Column(
            children: [
              Center(
                child: Container(
                  margin: const EdgeInsets.only(top: 10, bottom: 4),
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: scheme.outlineVariant,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              Expanded(
                child: SubagentDetailView(
                  source: source,
                  serverAddress: serverAddress,
                  repository: repository,
                  scrollController: scrollController,
                  onClose: () => Navigator.of(sheetCtx).pop(),
                  onInspectFileChange: onInspectFileChange,
                  onDownloadFile: onDownloadFile,
                  canEditModel: canEditModel,
                  availableModels: availableModels,
                  onChangeModel: onChangeModel,
                  onCancelTask: onCancelTask,
                  onCancelled: onCancelled,
                  onStopTurn: onStopTurn,
                  childStream: childStream,
                  chatStream: chatStream,
                  planStream: planStream,
                  sessionUpdateStream: sessionUpdateStream,
                  connectEvents: connectEvents,
                ),
              ),
            ],
          );
        },
      );
    },
  );
}
