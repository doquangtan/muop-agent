import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_linear_progress.dart';
import 'package:muop_agent/features/server_files/domain/server_files_repository.dart';
import 'package:muop_agent/features/server_files/presentation/downloaded_file_action.dart';
import 'package:muop_agent/features/sftp/data/download_queue.dart';
import 'package:muop_agent/features/sftp/presentation/download_progress.dart';

String downloadStatusText(DownloadJob job) => switch (job.status) {
  DownloadStatus.queued => 'Đang chờ',
  DownloadStatus.downloading => switch (job.percent) {
    100 => 'Đang lưu…',
    final percent? => '$percent%',
    null =>
      job.received > 0 ? formatDownloadSize(job.received) : 'Đang chuẩn bị…',
  },
  DownloadStatus.completed => 'Đã tải xong',
  DownloadStatus.failed => 'Tải thất bại',
};

Future<void> showDownloadQueue(
  BuildContext context,
  DownloadQueue queue,
  ServerFilesRepository files, {
  String? address,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (context) => SafeArea(
      top: false,
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.56,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Tải xuống',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ),
                  IconButton(
                    tooltip: 'Đóng',
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListenableBuilder(
                listenable: queue,
                builder: (context, _) {
                  final jobs = queue.jobs
                      .where(
                        (job) => address == null || job.key.address == address,
                      )
                      .toList();
                  if (jobs.isEmpty) {
                    return const Center(child: Text('Chưa có tệp tải xuống'));
                  }
                  return ListView.builder(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    itemCount: jobs.length,
                    itemBuilder: (context, index) => _DownloadRow(
                      job: jobs[jobs.length - 1 - index],
                      queue: queue,
                      files: files,
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class DownloadQueueBanner extends StatelessWidget {
  const DownloadQueueBanner({
    super.key,
    required this.queue,
    required this.files,
    required this.address,
  });

  final DownloadQueue queue;
  final ServerFilesRepository files;
  final String address;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: queue,
      builder: (context, _) {
        final jobs = queue.jobs.where((job) => job.key.address == address);
        if (jobs.isEmpty) return const SizedBox.shrink();
        final active = jobs.where((job) => job.busy).toList();
        final job = active.isEmpty ? jobs.last : active.first;
        final summary = active.length > 1
            ? '${active.length} tệp trong hàng đợi'
            : job.name;
        return ListTile(
          key: const Key('download-queue-banner'),
          dense: true,
          leading: const Icon(Icons.download_for_offline_outlined, size: 19),
          title: Text(summary, maxLines: 1, overflow: TextOverflow.ellipsis),
          trailing: Text(downloadStatusText(job)),
          onTap: () =>
              showDownloadQueue(context, queue, files, address: address),
        );
      },
    );
  }
}

class _DownloadRow extends StatelessWidget {
  const _DownloadRow({
    required this.job,
    required this.queue,
    required this.files,
  });

  final DownloadJob job;
  final DownloadQueue queue;
  final ServerFilesRepository files;

  @override
  Widget build(BuildContext context) {
    final result = job.result;
    final savedPath = result?.savedPath ?? '';
    final action = DownloadedFileAction.forName(job.name);
    final percent = job.percent;
    return Padding(
      key: ValueKey(job.key),
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  job.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                downloadStatusText(job),
                style: Theme.of(context).textTheme.labelMedium,
              ),
            ],
          ),
          if (job.status == DownloadStatus.downloading) ...[
            const SizedBox(height: 5),
            if (percent == null)
              const ThrottledLinearProgress(minHeight: 3)
            else
              LinearProgressIndicator(
                value: DownloadProgress(job.received, job.total).fraction,
                minHeight: 3,
              ),
          ],
          if (job.status == DownloadStatus.failed)
            Text(
              result?.error.isNotEmpty == true
                  ? result!.error
                  : 'Không tải được tệp',
              style: TextStyle(color: context.scheme.error),
            ),
          if (!job.busy)
            Row(
              children: [
                if (result?.ok == true && savedPath.isNotEmpty)
                  TextButton.icon(
                    onPressed: () => action.launch(context, files, savedPath),
                    icon: Icon(action.icon, size: 16),
                    label: Text(action.label),
                  ),
                const Spacer(),
                IconButton(
                  tooltip: 'Bỏ khỏi danh sách tải xuống',
                  onPressed: () => queue.dismiss(job),
                  icon: const Icon(Icons.close_rounded, size: 16),
                ),
              ],
            ),
        ],
      ),
    );
  }
}
