import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/widgets/desktop_panel.dart';
import 'package:muop_agent/core/widgets/glass_scaffold.dart';
import 'package:muop_agent/features/projects/presentation/project_tree_explorer.dart';
import 'package:muop_agent/features/server_files/presentation/server_file_browser_sheet.dart';

/// Mục tiêu project hiện tại của Explore (cập nhật theo conversation / project đang mở).
class ExploreTarget {
  const ExploreTarget({
    required this.projectRoot,
    this.projectName = '',
    this.fileStatuses = const {},
  });

  final String projectRoot;
  final String projectName;
  final Map<String, ExplorerChangeStatus> fileStatuses;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ExploreTarget &&
          projectRoot == other.projectRoot &&
          projectName == other.projectName &&
          mapEquals(fileStatuses, other.fileStatuses);

  @override
  int get hashCode => Object.hash(
    projectRoot,
    projectName,
    Object.hashAll(fileStatuses.entries),
  );
}

/// Màn Explore cây thư mục của project mở từ mục chức năng ở sidebar.
/// Bấm vào tệp sẽ mở trình xem code / diff ngay trong cùng panel (hỗ trợ chia đôi với chat).
class ExplorePanelScreen extends ConsumerWidget {
  const ExplorePanelScreen({
    super.key,
    required this.onDownloadFile,
    this.targetListenable,
    this.projectRoot = '',
    this.projectName = '',
    this.fileStatuses = const {},
  });

  final ValueListenable<ExploreTarget>? targetListenable;
  final String projectRoot;
  final String projectName;
  final Map<String, ExplorerChangeStatus> fileStatuses;
  final ValueChanged<String> onDownloadFile;

  Widget _buildForTarget(
    BuildContext context,
    String serverAddress,
    ExploreTarget target,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final title = target.projectName.trim().isNotEmpty
        ? 'Explore · ${target.projectName.trim()}'
        : 'Explore';

    return GlassScreenScaffold(
      title: title,
      body: target.projectRoot.trim().isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.account_tree_outlined,
                      size: 40,
                      color: colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'Chọn một project để xem cây thư mục',
                      textAlign: TextAlign.center,
                      style: textTheme.bodyMedium?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            )
          : ProjectTreeExplorer(
              key: ValueKey('$serverAddress-${target.projectRoot}'),
              serverAddress: serverAddress,
              rootPath: target.projectRoot,
              selectedFilePath: null,
              fileStatuses: target.fileStatuses,
              onOpenFile: (path) => openPanelPage(
                context,
                _ExploreFileScreen(
                  serverAddress: serverAddress,
                  filePath: path,
                  onDownloadFile: onDownloadFile,
                ),
              ),
            ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final serverAddress = ref.watch(serverAddressProvider);
    final listenable = targetListenable;
    if (listenable != null) {
      return ValueListenableBuilder<ExploreTarget>(
        valueListenable: listenable,
        builder: (context, target, _) =>
            _buildForTarget(context, serverAddress, target),
      );
    }
    return _buildForTarget(
      context,
      serverAddress,
      ExploreTarget(
        projectRoot: projectRoot,
        projectName: projectName,
        fileStatuses: fileStatuses,
      ),
    );
  }
}

class _ExploreFileScreen extends StatelessWidget {
  const _ExploreFileScreen({
    required this.serverAddress,
    required this.filePath,
    required this.onDownloadFile,
  });

  final String serverAddress;
  final String filePath;
  final ValueChanged<String> onDownloadFile;

  @override
  Widget build(BuildContext context) {
    final fileName =
        filePath.split('/').where((s) => s.isNotEmpty).lastOrNull ?? filePath;
    return GlassScreenScaffold(
      title: fileName,
      body: FileDiffAndContentPane(
        key: ValueKey(filePath),
        serverAddress: serverAddress,
        filePath: filePath,
        onDownloadFile: onDownloadFile,
        onClose: () => closePanelPage(context),
      ),
    );
  }
}
