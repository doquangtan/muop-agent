import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/glass_scaffold.dart';
import 'package:muop_agent/features/explore/presentation/explore_workbench.dart';
import 'package:muop_agent/features/explore/presentation/state/explore_workbench_state.dart';
import 'package:muop_agent/features/projects/presentation/project_tree_explorer.dart';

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
    final colorScheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final title = target.projectName.trim().isNotEmpty
        ? 'Explore · ${target.projectName.trim()}'
        : 'Explore';

    return GlassScreenScaffold(
      title: title,
      bodyBackgroundColor: colorScheme.surface,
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
          : ExploreWorkbench(
              key: ValueKey(
                ExploreWorkbenchKey(
                  serverAddress: serverAddress,
                  projectRoot: target.projectRoot,
                ),
              ),
              serverAddress: serverAddress,
              projectRoot: target.projectRoot,
              projectName: target.projectName,
              fileStatuses: target.fileStatuses,
              onDownloadFile: onDownloadFile,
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
