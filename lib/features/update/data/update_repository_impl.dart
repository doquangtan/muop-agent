import 'dart:async';
import 'dart:convert';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/update/domain/update_entities.dart';
import 'package:muop_agent/features/update/domain/update_repository.dart';

const _updateTimeout = Duration(seconds: 20);

/// Triển khai [UpdateRepository] qua REST (`/api/update/*`) và Socket.IO (`update:status`).
/// Không dùng `dart:io`, không polling; mọi cập nhật từ máy chủ được chia sẻ qua một [statusStream] duy nhất.
class UpdateRepositoryImpl implements UpdateRepository {
  UpdateRepositoryImpl(this._gateway) {
    _socketSub = _gateway.on('update:status').listen(_onSocketUpdate);
  }

  final SocketTransport _gateway;
  final StreamController<UpdateStatus> _statusController =
      StreamController<UpdateStatus>.broadcast();
  StreamSubscription<dynamic>? _socketSub;

  UpdateStatus? _latestStatus;
  String? _latestBaseUrl;

  void _onSocketUpdate(dynamic raw) {
    final map = _normalizeMap(raw);
    if (map == null) return;
    final status = UpdateStatus.fromJson(map);
    final base = _gateway.connectedBaseUrl.isNotEmpty
        ? normalizeBaseUrl(_gateway.connectedBaseUrl)
        : _latestBaseUrl;
    _publish(status, baseUrl: base);
  }

  void _publish(UpdateStatus status, {String? baseUrl}) {
    if (baseUrl != null && baseUrl.isNotEmpty) {
      _latestBaseUrl = baseUrl;
    }
    _latestStatus = status;
    if (!_statusController.isClosed) {
      _statusController.add(status);
    }
  }

  /// Hủy đăng ký sự kiện (chỉ cần gọi trong test hoặc khi giải phóng hoàn toàn).
  void dispose() {
    _socketSub?.cancel();
    _statusController.close();
  }

  @override
  UpdateStatus? statusFor(String serverAddress) {
    final cached = _latestStatus;
    if (cached == null) return null;
    final wanted = serverAddress.trim().isEmpty
        ? ''
        : normalizeBaseUrl(serverAddress);
    if (_latestBaseUrl == null || wanted.isEmpty || _latestBaseUrl == wanted) {
      return cached;
    }
    return null;
  }

  @override
  Stream<UpdateStatus> get statusStream => _statusController.stream;

  @override
  bool get isSocketConnected => _gateway.connected;

  @override
  Stream<bool> get socketConnectedStream => _gateway.statusStream;

  @override
  Future<UpdateStatus> fetchStatus(String serverAddress) =>
      _statusRequest(serverAddress, 'GET', '/api/update/status');

  @override
  Future<UpdateStatus> checkUpdate(String serverAddress) =>
      _statusRequest(serverAddress, 'POST', '/api/update/check');

  @override
  Future<UpdateStatus> downloadUpdate(String serverAddress) =>
      _statusRequest(serverAddress, 'POST', '/api/update/download');

  @override
  Future<UpdateStatus> cancelUpdate(String serverAddress) =>
      _statusRequest(serverAddress, 'POST', '/api/update/cancel');

  @override
  Future<UpdateApplyResult> applyUpdate(
    String serverAddress, {
    String? password,
    bool savePassword = false,
    bool force = false,
  }) async {
    if (serverAddress.trim().isEmpty) {
      return UpdateApplyResult.failure('Chưa cấu hình địa chỉ máy chủ.');
    }
    final baseUrl = normalizeBaseUrl(serverAddress);
    final body = <String, dynamic>{
      if (password != null && password.isNotEmpty) 'password': password,
      if (savePassword) 'savePassword': true,
      if (force) 'force': true,
    };
    try {
      final reply = await httpRequest(
        'POST',
        Uri.parse('$baseUrl/api/update/apply'),
        json: body,
        timeout: _updateTimeout,
      );
      final map = _tryDecodeMap(reply.text);
      if (map != null) {
        final result = UpdateApplyResult.fromJson(
          map,
          httpStatus: reply.status,
        );
        if (result.status != null) {
          _publish(result.status!, baseUrl: baseUrl);
        }
        return result;
      }
      return UpdateApplyResult.failure(
        'Phản hồi không hợp lệ từ máy chủ (HTTP ${reply.status}).',
        httpStatus: reply.status,
      );
    } on TimeoutException {
      return UpdateApplyResult.failure(
        'Hết thời gian chờ phản hồi từ máy chủ.',
      );
    } catch (_) {
      return UpdateApplyResult.failure(
        'Không kết nối được máy chủ. Thử lại sau.',
      );
    }
  }

  @override
  Future<UpdateConfigResult> fetchConfig(String serverAddress) =>
      _configRequest(serverAddress, 'GET', '/api/update/config');

  @override
  Future<UpdateConfigResult> saveConfig(
    String serverAddress,
    UpdateConfig config,
  ) => _configRequest(
    serverAddress,
    'POST',
    '/api/update/config',
    body: config.toJson(),
  );

  Future<UpdateStatus> _statusRequest(
    String serverAddress,
    String method,
    String path,
  ) async {
    if (serverAddress.trim().isEmpty) {
      return UpdateStatus.failure('Chưa cấu hình địa chỉ máy chủ.');
    }
    final baseUrl = normalizeBaseUrl(serverAddress);
    try {
      final reply = await httpRequest(
        method,
        Uri.parse('$baseUrl$path'),
        timeout: _updateTimeout,
      );
      final map = _tryDecodeMap(reply.text);
      if (map != null) {
        if (reply.status >= 400) {
          final err = '${map['error'] ?? ''}'.trim();
          return UpdateStatus.failure(
            err.isNotEmpty ? err : 'Lỗi máy chủ (HTTP ${reply.status}).',
          );
        }
        final parsed = UpdateStatus.fromJson(map);
        _publish(parsed, baseUrl: baseUrl);
        return parsed;
      }
      return UpdateStatus.failure(
        'Phản hồi không hợp lệ từ máy chủ (HTTP ${reply.status}).',
      );
    } on TimeoutException {
      return UpdateStatus.failure('Hết thời gian chờ phản hồi từ máy chủ.');
    } catch (_) {
      return UpdateStatus.failure('Không kết nối được máy chủ. Thử lại sau.');
    }
  }

  Future<UpdateConfigResult> _configRequest(
    String serverAddress,
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) async {
    if (serverAddress.trim().isEmpty) {
      return UpdateConfigResult.failure('Chưa cấu hình địa chỉ máy chủ.');
    }
    final baseUrl = normalizeBaseUrl(serverAddress);
    try {
      final reply = await httpRequest(
        method,
        Uri.parse('$baseUrl$path'),
        json: body,
        timeout: _updateTimeout,
      );
      final map = _tryDecodeMap(reply.text);
      if (map != null) {
        if (reply.status >= 400) {
          final err = '${map['error'] ?? ''}'.trim();
          return UpdateConfigResult.failure(
            err.isNotEmpty ? err : 'Lỗi máy chủ (HTTP ${reply.status}).',
          );
        }
        final result = UpdateConfigResult.fromJson(map);
        if (result.ok && _latestStatus != null && _latestBaseUrl == baseUrl) {
          _publish(
            _latestStatus!.copyWith(config: result.config),
            baseUrl: baseUrl,
          );
        }
        return result;
      }
      return UpdateConfigResult.failure(
        'Phản hồi không hợp lệ từ máy chủ (HTTP ${reply.status}).',
      );
    } on TimeoutException {
      return UpdateConfigResult.failure(
        'Hết thời gian chờ phản hồi từ máy chủ.',
      );
    } catch (_) {
      return UpdateConfigResult.failure(
        'Không kết nối được máy chủ. Thử lại sau.',
      );
    }
  }

  static Map<String, dynamic>? _tryDecodeMap(String raw) {
    if (raw.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return null;
  }

  static Map<String, dynamic>? _normalizeMap(dynamic raw) {
    final value = raw is List && raw.isNotEmpty ? raw.first : raw;
    if (value is Map) return Map<String, dynamic>.from(value);
    return null;
  }
}
