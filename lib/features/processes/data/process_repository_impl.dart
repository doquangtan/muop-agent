import 'dart:async';

import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/processes/domain/process_entities.dart';
import 'package:muop_agent/features/processes/domain/process_repository.dart';

class ProcessRepositoryImpl implements ProcessRepository {
  ProcessRepositoryImpl(this._gateway);

  final SocketGateway _gateway;

  @override
  Future<ProcessSnapshotResult> fetchSnapshot(
    String address, {
    required int hostId,
  }) async {
    try {
      final (_, json) = await restRequest(
        address,
        'GET',
        '/api/processes?hostId=$hostId',
        timeout: const Duration(seconds: 45),
      );
      return ProcessSnapshotResult.fromJson(json);
    } catch (e) {
      return ProcessSnapshotResult.failure('Không gọi được server: $e');
    }
  }

  /// `process:update` của máy đang xem. Vào room khi bắt đầu nghe, rời room khi hủy đăng ký.
  @override
  Stream<ProcessSnapshotResult> watchProcesses(int hostId) {
    final controller = StreamController<ProcessSnapshotResult>();
    StreamSubscription<dynamic>? updates;
    StreamSubscription<void>? reconnects;

    // Server quên room khi socket ngắt, nên vào lại sau mỗi lần kết nối lại
    Future<void> join() async {
      try {
        await _gateway.emitWithAck('process:watch', {'hostId': hostId});
      } catch (_) {
        // Chưa kết nối: sẽ vào room khi kết nối xong
      }
    }

    controller.onListen = () {
      updates = _gateway.on('process:update').listen((data) {
        if (controller.isClosed || data is! Map) return;
        final map = Map<String, dynamic>.from(data);
        if ('${map['hostId'] ?? ''}' != '$hostId') return;
        controller.add(ProcessSnapshotResult(
          ok: map['ok'] == true,
          error: '${map['error'] ?? ''}',
          snapshot: map['snapshot'] is Map
              ? ProcessSnapshot.fromJson(
                  Map<String, dynamic>.from(map['snapshot'] as Map))
              : null,
        ));
      });
      reconnects = _gateway.connectEvents.listen((_) => unawaited(join()));
      unawaited(join());
    };
    controller.onCancel = () {
      updates?.cancel();
      reconnects?.cancel();
      _gateway.emit('process:unwatch', {'hostId': hostId});
    };
    return controller.stream;
  }

  @override
  Future<ProcessKillResult> killProcess(
    String address, {
    required int hostId,
    required int pid,
    required String signal,
    String password = '',
  }) async {
    try {
      final (_, json) = await restRequest(
        address,
        'POST',
        '/api/processes/kill',
        body: {
          'hostId': hostId,
          'pid': pid,
          'signal': signal,
          if (password.isNotEmpty) 'password': password,
        },
        timeout: const Duration(seconds: 60),
      );
      return ProcessKillResult.fromJson(json);
    } catch (e) {
      return ProcessKillResult.failure('Không gọi được server: $e');
    }
  }
}
