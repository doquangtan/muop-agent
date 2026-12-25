import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import 'package:muop_agent/features/server_files/domain/server_file_entities.dart';
import 'package:muop_agent/features/server_files/domain/server_files_repository.dart';

typedef DownloadKey = ({String address, int hostId, String path});
typedef DownloadWork = Future<FileDownloadResult> Function(
  void Function(int received, int total) onProgress,
);

enum DownloadStatus { queued, downloading, completed, failed }

/// Công việc sống theo ứng dụng, độc lập với màn hình đã tạo nó.
class DownloadJob {
  DownloadJob._(this.key, this.name);

  final DownloadKey key;
  final String name;
  final _completion = Completer<FileDownloadResult>();
  DownloadStatus _status = DownloadStatus.queued;
  int _received = 0;
  int _total = -1;
  FileDownloadResult? _result;

  DownloadStatus get status => _status;
  int get received => _received;
  int get total => _total;
  FileDownloadResult? get result => _result;
  Future<FileDownloadResult> get done => _completion.future;
  bool get busy =>
      status == DownloadStatus.queued || status == DownloadStatus.downloading;
  int? get percent =>
      total > 0 ? (received * 100 ~/ total).clamp(0, 100) : null;
}

/// Xử lý theo thứ tự đưa vào hàng đợi, tối đa ba luồng đồng thời.
class DownloadQueue extends ChangeNotifier {
  DownloadQueue({this.maxParallel = 3}) : assert(maxParallel > 0);

  final int maxParallel;
  final _jobs = <DownloadKey, DownloadJob>{};
  final _waiting = Queue<({DownloadJob job, DownloadWork work})>();
  int _running = 0;
  bool _disposed = false;

  Iterable<DownloadJob> get jobs => _jobs.values;
  DownloadJob? jobFor(DownloadKey key) => _jobs[key];
  bool isBusy(DownloadKey key) => _jobs[key]?.busy == true;

  DownloadJob enqueueServerFile(
    ServerFilesRepository repository, {
    required String address,
    required String path,
  }) => enqueue(
    key: (address: address, hostId: 0, path: path),
    name: path.split('/').last,
    work: (onProgress) => repository.downloadFileFromServer(
      address: address,
      remotePath: path,
      onProgress: onProgress,
    ),
  );

  DownloadJob enqueue({
    required DownloadKey key,
    required String name,
    required DownloadWork work,
  }) {
    final existing = jobFor(key);
    if (existing != null && existing.busy) return existing;

    final job = DownloadJob._(key, name);
    _jobs.remove(key);
    _jobs[key] = job;
    _waiting.add((job: job, work: work));
    _publish();
    _drain();
    return job;
  }

  void dismiss(DownloadJob job) {
    if (job.busy || !identical(jobFor(job.key), job)) return;
    _jobs.remove(job.key);
    _publish();
  }

  void _drain() {
    while (_running < maxParallel && _waiting.isNotEmpty) {
      final task = _waiting.removeFirst();
      _running++;
      task.job._status = DownloadStatus.downloading;
      _publish();
      unawaited(_run(task.job, task.work));
    }
  }

  Future<void> _run(DownloadJob job, DownloadWork work) async {
    FileDownloadResult result;
    final clock = Stopwatch()..start();
    var lastUpdate = -200;
    try {
      result = await work((received, total) {
        final totalChanged = total != job._total;
        job._received = received;
        job._total = total;
        final now = clock.elapsedMilliseconds;
        if (totalChanged || now - lastUpdate >= 200) {
          lastUpdate = now;
          _publish();
        }
      });
    } catch (error) {
      result = FileDownloadResult(
        ok: false,
        savedPath: '',
        sizeBytes: 0,
        error: '$error',
      );
    }
    job._result = result;
    job._status = result.ok ? DownloadStatus.completed : DownloadStatus.failed;
    _running--;
    job._completion.complete(result);
    // Giữ lịch sử gần nhất, không loại lượt đang chờ hoặc đang tải.
    final finished = jobs.where((item) => !item.busy).toList();
    for (final item in finished.take(
      finished.length > 100 ? finished.length - 100 : 0,
    )) {
      _jobs.remove(item.key);
    }
    _publish();
    _drain();
  }

  void _publish() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
