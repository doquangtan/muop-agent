import 'dart:async';
import 'dart:convert';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/desktop/domain/desktop_entities.dart';
import 'package:muop_agent/features/desktop/domain/desktop_repository.dart';

/// Hạn chờ gọi `/api/desktop/*` (máy chủ giới hạn 12 giây cho mỗi thao tác AT-SPI/shell).
const _desktopTimeout = Duration(seconds: 18);

class DesktopRepositoryImpl implements DesktopRepository {
  DesktopRepositoryImpl(this._gateway);

  final SocketGateway _gateway;

  @override
  Stream<DesktopPolicyEvent> get policyEvents => _gateway
      .on('desktop:policy')
      .map(_normalizeMap)
      .where((m) => m != null)
      .map((m) => DesktopPolicyEvent.fromJson(m!));

  @override
  Future<DesktopStatus> fetchStatus(String serverAddress) => _request(
    serverAddress,
    'GET',
    '/api/desktop/status',
    parse: DesktopStatus.fromJson,
    onFailure: DesktopStatus.failure,
  );

  @override
  Future<DesktopActionOutcome> enableA11y(String serverAddress) => _request(
    serverAddress,
    'POST',
    '/api/desktop/a11y/enable',
    parse: DesktopActionOutcome.fromJson,
    onFailure: DesktopActionOutcome.failure,
  );

  @override
  Future<DesktopAppsResult> fetchApps(
    String serverAddress, {
    bool onlyWithWindows = true,
  }) => _request(
    serverAddress,
    'GET',
    '/api/desktop/apps?onlyWithWindows=${onlyWithWindows ? 'true' : 'false'}',
    parse: DesktopAppsResult.fromJson,
    onFailure: DesktopAppsResult.failure,
  );

  @override
  Future<DesktopTreeResult> fetchTree(
    String serverAddress, {
    String? ref,
    String? app,
    String? window,
    int maxDepth = 4,
    int maxNodes = 200,
    bool interactiveOnly = true,
  }) => _request(
    serverAddress,
    'POST',
    '/api/desktop/tree',
    body: {
      if (ref != null && ref.isNotEmpty) 'ref': ref,
      if (app != null && app.isNotEmpty) 'app': app,
      if (window != null && window.isNotEmpty) 'window': window,
      'maxDepth': maxDepth,
      'maxNodes': maxNodes,
      'interactiveOnly': interactiveOnly,
    },
    parse: DesktopTreeResult.fromJson,
    onFailure: DesktopTreeResult.failure,
  );

  @override
  Future<DesktopTreeResult> findNodes(
    String serverAddress, {
    String? app,
    String? window,
    String? role,
    String? name,
    String? nameContains,
    String? text,
    int limit = 30,
  }) => _request(
    serverAddress,
    'POST',
    '/api/desktop/find',
    body: {
      if (app != null && app.isNotEmpty) 'app': app,
      if (window != null && window.isNotEmpty) 'window': window,
      if (role != null && role.isNotEmpty) 'role': role,
      if (name != null && name.isNotEmpty) 'name': name,
      if (nameContains != null && nameContains.isNotEmpty)
        'nameContains': nameContains,
      if (text != null && text.isNotEmpty) 'text': text,
      'limit': limit,
    },
    parse: DesktopTreeResult.fromJson,
    onFailure: DesktopTreeResult.failure,
  );

  @override
  Future<DesktopActResult> act(
    String serverAddress, {
    required String ref,
    required String action,
    Object? value,
  }) => _request(
    serverAddress,
    'POST',
    '/api/desktop/act',
    body: {
      'ref': ref,
      'action': action,
      'value': ?value,
    },
    parse: DesktopActResult.fromJson,
    onFailure: DesktopActResult.failure,
  );

  @override
  Future<DesktopTextResult> textOp(
    String serverAddress, {
    required String ref,
    required String op,
    String? text,
    int? position,
  }) => _request(
    serverAddress,
    'POST',
    '/api/desktop/text',
    body: {
      'ref': ref,
      'op': op,
      'text': ?text,
      'position': ?position,
    },
    parse: DesktopTextResult.fromJson,
    onFailure: DesktopTextResult.failure,
  );

  @override
  Future<DesktopActionOutcome> launchApp(
    String serverAddress, {
    required String app,
    List<String> args = const [],
  }) => _request(
    serverAddress,
    'POST',
    '/api/desktop/launch',
    body: {
      'app': app,
      if (args.isNotEmpty) 'args': args,
    },
    parse: DesktopActionOutcome.fromJson,
    onFailure: DesktopActionOutcome.failure,
  );

  @override
  Future<DesktopActionOutcome> openTarget(
    String serverAddress, {
    required String target,
  }) => _request(
    serverAddress,
    'POST',
    '/api/desktop/open',
    body: {'target': target},
    parse: DesktopActionOutcome.fromJson,
    onFailure: DesktopActionOutcome.failure,
  );

  @override
  Future<DesktopMediaResult> mediaOp(
    String serverAddress, {
    required String op,
    String? player,
  }) => _request(
    serverAddress,
    'POST',
    '/api/desktop/media',
    body: {
      'op': op,
      if (player != null && player.isNotEmpty) 'player': player,
    },
    parse: DesktopMediaResult.fromJson,
    onFailure: DesktopMediaResult.failure,
  );

  @override
  Future<DesktopActionOutcome> fetchPolicy(String serverAddress) => _request(
    serverAddress,
    'GET',
    '/api/desktop/policy',
    parse: DesktopActionOutcome.fromJson,
    onFailure: DesktopActionOutcome.failure,
  );

  @override
  Future<DesktopActionOutcome> savePolicy(
    String serverAddress,
    PointerPolicy policy,
  ) => _request(
    serverAddress,
    'POST',
    '/api/desktop/policy',
    body: {'policy': policy.apiValue},
    parse: DesktopActionOutcome.fromJson,
    onFailure: DesktopActionOutcome.failure,
  );

  Future<T> _request<T>(
    String serverAddress,
    String method,
    String path, {
    Map<String, dynamic>? body,
    required T Function(Map<String, dynamic> json) parse,
    required T Function(String error) onFailure,
  }) async {
    if (serverAddress.trim().isEmpty) {
      return onFailure('Chưa cấu hình địa chỉ máy chủ.');
    }
    final baseUrl = normalizeBaseUrl(serverAddress);
    try {
      final reply = await httpRequest(
        method,
        Uri.parse('$baseUrl$path'),
        json: body,
        timeout: _desktopTimeout,
      );
      final map = _tryDecodeMap(reply.text);
      if (map != null) {
        if (reply.status >= 400) {
          final err = '${map['error'] ?? ''}'.trim();
          return onFailure(
            err.isNotEmpty ? err : 'Lỗi máy chủ (HTTP ${reply.status}).',
          );
        }
        return parse(map);
      }
      return onFailure('Phản hồi không hợp lệ từ máy chủ (HTTP ${reply.status}).');
    } on TimeoutException {
      return onFailure('Hết thời gian chờ phản hồi từ máy chủ.');
    } catch (_) {
      return onFailure('Không kết nối được máy chủ. Thử lại sau.');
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
