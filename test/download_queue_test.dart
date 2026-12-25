import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:muop_agent/features/server_files/domain/server_file_entities.dart';
import 'package:muop_agent/features/sftp/data/download_queue.dart';

void main() {
  test(
    'tải song song, chạy theo thứ tự chờ, gộp cùng tệp và tiếp tục khi lỗi',
    () async {
      final queue = DownloadQueue(maxParallel: 2);
      addTearDown(queue.dispose);
      final started = <String>[];
      final finish = <String, Completer<FileDownloadResult>>{};
      DownloadJob enqueue(String name) => queue.enqueue(
        key: (address: 'http://test', hostId: 1, path: '/$name'),
        name: name,
        work: (progress) {
          started.add(name);
          progress(50, 100);
          return finish
              .putIfAbsent(name, Completer<FileDownloadResult>.new)
              .future;
        },
      );

      final first = enqueue('first');
      final second = enqueue('second');
      final third = enqueue('third');
      expect(identical(enqueue('first'), first), isTrue);
      expect(started, ['first', 'second']);
      expect(first.percent, 50);
      expect(third.status, DownloadStatus.queued);

      finish['second']!.completeError(StateError('Lỗi đường truyền'));
      await second.done;
      expect(second.status, DownloadStatus.failed);
      expect(started, ['first', 'second', 'third']);
      expect(third.status, DownloadStatus.downloading);
      queue.dismiss(first);
      expect(queue.jobFor(first.key), same(first));

      const result = FileDownloadResult(
        ok: true,
        savedPath: '/saved',
        sizeBytes: 100,
      );
      finish['first']!.complete(result);
      finish['third']!.complete(result);
      await Future.wait([first.done, third.done]);
      expect(first.status, DownloadStatus.completed);
      expect(third.result?.savedPath, '/saved');
      queue.dismiss(second);
      expect(queue.jobFor(second.key), isNull);
    },
  );
}
