import 'dart:async';

import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/fsmount/domain/fsmount_entities.dart';
import 'package:muop_agent/features/fsmount/domain/fsmount_repository.dart';

class FsmountRepositoryImpl implements FsmountRepository {
  FsmountRepositoryImpl(this._gateway);

  final SocketGateway _gateway;

  /// Mount project qua mạng có thể mất vài giây (máy gốc phải trả lời), nên chờ lâu hơn đọc danh sách
  static const Duration _actionTimeout = Duration(seconds: 60);
  static const Duration _readTimeout = Duration(seconds: 15);

  @override
  Stream<void> get changes =>
      _gateway.on('fsmount:update').map((_) {});

  @override
  Future<MountListResult> listLocal(String address) =>
      _list(address, '/api/fsmount/list');

  @override
  Future<MountListResult> listPeer(String address) =>
      _list(address, '/api/bridge/fsmount');

  @override
  Future<MountActionResult> unmountLocal(
    String address, {
    required String mountPoint,
  }) => _post(address, '/api/fsmount/unmount', {'mountPoint': mountPoint});

  @override
  Future<MountActionResult> mountPeer(
    String address, {
    required String projectPath,
  }) => _post(address, '/api/bridge/fsmount/mount', {
    'projectPath': projectPath,
  });

  @override
  Future<MountActionResult> unmountPeer(
    String address, {
    required String projectPath,
  }) => _post(address, '/api/bridge/fsmount/unmount', {
    'projectPath': projectPath,
  });

  Future<MountListResult> _list(String address, String path) async {
    try {
      final (_, body) = await restRequest(
        address,
        'GET',
        path,
        timeout: _readTimeout,
      );
      if (body['ok'] != true) {
        return MountListResult.failure(_errorText(body));
      }
      final raw = body['mounts'];
      final mounts = raw is List
          ? [
              for (final item in raw)
                if (item is Map)
                  MountEntry.fromJson(Map<String, dynamic>.from(item)),
            ]
          : <MountEntry>[];
      return MountListResult(ok: true, mounts: mounts);
    } on TimeoutException {
      return MountListResult.failure('Quá thời gian chờ danh sách mount');
    } catch (e) {
      return MountListResult.failure('Không đọc được danh sách mount: $e');
    }
  }

  Future<MountActionResult> _post(
    String address,
    String path,
    Map<String, dynamic> body,
  ) async {
    try {
      final (_, reply) = await restRequest(
        address,
        'POST',
        path,
        body: body,
        timeout: _actionTimeout,
      );
      if (reply['ok'] == true) return const MountActionResult(ok: true);
      return MountActionResult.failure(_errorText(reply));
    } on TimeoutException {
      return MountActionResult.failure(
        'Quá thời gian chờ. Kiểm tra lại trạng thái mount.',
      );
    } catch (e) {
      return MountActionResult.failure('Không gọi được server: $e');
    }
  }

  String _errorText(Map<String, dynamic> body) {
    final error = body['error'];
    if (error is String && error.trim().isNotEmpty) return error;
    return 'Thao tác mount chưa thành công';
  }
}
