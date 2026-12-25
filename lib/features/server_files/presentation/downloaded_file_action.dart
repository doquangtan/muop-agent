import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/features/server_files/domain/server_files_repository.dart';

/// Hành động sau khi tải tệp. Android chia sẻ APK qua bảng chia sẻ hệ thống.
enum DownloadedFileAction {
  open('Mở tệp', Icons.open_in_new_rounded),
  share('Chia sẻ', Icons.share_rounded);

  const DownloadedFileAction(this.label, this.icon);

  final String label;
  final IconData icon;

  static DownloadedFileAction forName(String name) {
    if (!kIsWeb &&
        defaultTargetPlatform == TargetPlatform.android &&
        name.toLowerCase().endsWith('.apk')) {
      return share;
    }
    return open;
  }

  Future<void> launch(
    BuildContext context,
    ServerFilesRepository repository,
    String savedPath,
  ) async {
    final result = await repository.openDownloadedFile(savedPath);
    if (!result.ok && context.mounted) {
      final message = this == share
          ? 'Không thể chia sẻ tệp'
          : 'Không thể mở tệp';
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text('$message. ${result.error}')));
    }
  }
}
