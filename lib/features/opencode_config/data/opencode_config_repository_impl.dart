import 'dart:async';

import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/opencode_config/domain/opencode_config_entities.dart';
import 'package:muop_agent/features/opencode_config/domain/opencode_config_repository.dart';

typedef OpencodeRestRequester = Future<(int, Map<String, dynamic>)> Function(
  String address,
  String method,
  String path, {
  Map<String, dynamic>? body,
  Duration timeout,
});

/// Triển khai [OpencodeConfigRepository] gọi REST `/api/opencode/*` và nghe socket `opencode:config:update`.
class OpencodeConfigRepositoryImpl implements OpencodeConfigRepository {
  OpencodeConfigRepositoryImpl(
    this._gateway, {
    OpencodeRestRequester? requester,
  }) : _requester = requester ?? restRequest;

  final SocketTransport _gateway;
  final OpencodeRestRequester _requester;

  static const _defaultTimeout = Duration(seconds: 15);
  static const _saveTimeout = Duration(seconds: 20);

  @override
  Stream<void> get configUpdates =>
      _gateway.on('opencode:config:update').map((_) {});

  @override
  Future<OpencodeResult<OpencodeStatus>> fetchStatus(String serverAddress) =>
      _call(
        serverAddress,
        'GET',
        '/api/opencode/status',
        parse: OpencodeStatus.fromJson,
        fallbackError: 'Không tải được trạng thái opencode.',
      );

  @override
  Future<OpencodeResult<OpencodeConfigData>> fetchConfig(
    String serverAddress,
  ) => _call(
    serverAddress,
    'GET',
    '/api/opencode/config',
    parse: OpencodeConfigData.fromJson,
    fallbackError: 'Không tải được cấu hình opencode.',
  );

  @override
  Future<OpencodeResult<List<OpencodeModelEntry>>> fetchModels(
    String serverAddress,
  ) => _call(
    serverAddress,
    'GET',
    '/api/opencode/models',
    parse: (json) {
      final rawList = json['items'] ?? json['models'];
      if (rawList is! List) return const <OpencodeModelEntry>[];
      return List.unmodifiable([
        for (final item in rawList)
          if (item is Map)
            OpencodeModelEntry.fromJson(Map<String, dynamic>.from(item)),
      ]);
    },
    fallbackError: 'Không tải được danh sách model opencode.',
  );

  @override
  Future<OpencodeResult<OpencodeConfigData>> saveConfig(
    String serverAddress,
    Map<String, dynamic> config,
  ) => _call(
    serverAddress,
    'PUT',
    '/api/opencode/config',
    body: {'config': config},
    timeout: _saveTimeout,
    parse: OpencodeConfigData.fromJson,
    fallbackError: 'Không lưu được cấu hình opencode.',
  );

  @override
  Future<OpencodeResult<OpencodeConfigData>> saveRawConfig(
    String serverAddress,
    String raw,
  ) => _call(
    serverAddress,
    'PUT',
    '/api/opencode/config',
    body: {'raw': raw},
    timeout: _saveTimeout,
    parse: OpencodeConfigData.fromJson,
    fallbackError: 'Không lưu được cấu hình JSON thô.',
  );

  @override
  Future<OpencodeResult<OpencodeValidationResult>> validateConfig(
    String serverAddress, {
    Map<String, dynamic>? config,
    String? raw,
  }) => _call(
    serverAddress,
    'POST',
    '/api/opencode/config/validate',
    body: {'config': ?config, 'raw': ?raw},
    parse: OpencodeValidationResult.fromJson,
    fallbackError: 'Không kiểm tra hợp lệ được cấu hình opencode.',
  );

  Future<OpencodeResult<T>> _call<T>(
    String serverAddress,
    String method,
    String path, {
    Map<String, dynamic>? body,
    Duration timeout = _defaultTimeout,
    required T Function(Map<String, dynamic>) parse,
    required String fallbackError,
  }) async {
    try {
      final (status, json) = await _requester(
        serverAddress,
        method,
        path,
        body: body,
        timeout: timeout,
      );
      if (status < 200 || status >= 300) {
        return OpencodeResult.failure(
          _errorFromReply(status, json, fallbackError),
        );
      }
      final serverErr = '${json['error'] ?? ''}'.trim();
      if (serverErr.isNotEmpty) {
        return OpencodeResult.failure(serverErr);
      }
      return OpencodeResult.success(parse(json));
    } on TimeoutException {
      return const OpencodeResult.failure(
        'Quá thời gian phản hồi từ máy chủ. Vui lòng thử lại.',
      );
    } catch (e) {
      return OpencodeResult.failure('Không kết nối được máy chủ: $e');
    }
  }

  static String _errorFromReply(
    int status,
    Map<String, dynamic> json,
    String fallback,
  ) {
    final detail = '${json['error'] ?? ''}'.trim();
    if (detail.isNotEmpty) return detail;
    if (status == 404) {
      return 'Máy chủ chưa hỗ trợ API cấu hình opencode (HTTP 404).';
    }
    return '$fallback (HTTP $status)';
  }
}
