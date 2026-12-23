import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:socket_io_client/socket_io_client.dart' as io;

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/proxy_auth_session.dart';

/// Thời gian tối đa chờ ack của một lệnh socket. Nếu socket đứt giữa chừng,
/// ack sẽ không bao giờ tới, nên phải có giới hạn để giao diện không quay mãi.
const Duration sshAckTimeout = Duration(seconds: 10);

/// Chờ ack lần đầu của lệnh SSH; nếu quá hạn thì socket được coi là đã chết, kết nối lại và thử lại một lần.
/// Lúc bình thường ack về trong 40–300ms, nên ngưỡng ngắn không gây thử lại vô ích.
const Duration sshFirstAckTimeout = Duration(seconds: 5);

/// Giao diện tối thiểu của cổng Socket.IO để controller/repository có thể test với gateway giả.
abstract class SocketTransport {
  String get connectedBaseUrl;
  bool get connected;
  Stream<bool> get statusStream;
  Stream<void> get connectEvents;
  Stream<dynamic> on(String event);
  void emit(String event, [dynamic data]);
  Future<dynamic> emitWithAck(String event, dynamic data);
}

/// Kết nối Socket.IO duy nhất tới Rust Server.
/// Các feature đăng ký event qua [on]; gateway không biết nghiệp vụ của từng event.
class SocketGateway implements SocketTransport {
  io.Socket? _socket;
  String _connectedBaseUrl = '';
  bool _connected = false;
  bool _connecting = false;
  int _connectGeneration = 0;
  int _proxyRetryCount = 0;
  Timer? _proxyReconnectTimer;
  DateTime? _lastProxyRefreshAt;

  final StreamController<bool> _statusController =
      StreamController<bool>.broadcast();

  /// Phát khi vừa kết nối, hoặc khi được yêu cầu đồng bộ lại trên kết nối đang có
  final StreamController<void> _connectController =
      StreamController<void>.broadcast();
  final Map<String, StreamController<dynamic>> _events = {};

  @override
  String get connectedBaseUrl => _connectedBaseUrl;
  @override
  bool get connected => _connected;
  @override
  Stream<bool> get statusStream => _statusController.stream;
  @override
  Stream<void> get connectEvents => _connectController.stream;

  /// Luồng dữ liệu của một event Socket.IO (đăng ký trước hoặc sau khi kết nối đều được)
  @override
  Stream<dynamic> on(String event) {
    final existing = _events[event];
    if (existing != null) return existing.stream;
    final controller = StreamController<dynamic>.broadcast();
    _events[event] = controller;
    _attach(event);
    return controller.stream;
  }

  void _attach(String event) {
    final socket = _socket;
    if (socket == null) return;
    socket.on(event, (data) {
      final controller = _events[event];
      if (controller != null && !controller.isClosed) controller.add(data);
    });
  }

  /// Kết nối tới [baseUrl]. Nếu đã kết nối (hoặc đang kết nối) tới cùng địa chỉ thì giữ nguyên kết nối đó.
  /// Khi đi qua Proxy sẽ tự động ký lại đủ 6 header bảo mật (Bearer + X-Muop-Node + Edge_Token + Ed25519)
  /// với `ts` + `nonce` MỚI cho cả lần kết nối đầu lẫn mỗi lần reconnect (tránh `LOCAL_SIG_REPLAY`).
  void connect(String baseUrl, {bool forceNew = false}) {
    final existing = _socket;
    if (!forceNew && _connectedBaseUrl == baseUrl) {
      // Đang trong quá trình ký header / bắt tay WS tới đúng địa chỉ này -> không hủy giữa chừng!
      if (_connecting) return;
      if (existing != null) {
        if (existing.connected) {
          _connectController.add(null);
          return;
        }
        final uri = Uri.tryParse(baseUrl);
        final isProxy =
            uri != null &&
            ProxyAuthSession.instance.sessionForUriSync(uri) != null;
        if (!isProxy) {
          existing.connect();
          return;
        }
      }
    }

    disconnect();
    _connectedBaseUrl = baseUrl;
    _connecting = true;
    final gen = ++_connectGeneration;
    unawaited(_connectSigned(baseUrl, gen));
  }

  Future<void> _connectSigned(String baseUrl, int generation) async {
    final endpoint = socketIoEndpointFor(baseUrl);
    final uri = Uri.tryParse(
      '${endpoint.origin}${endpoint.path}?EIO=4&transport=websocket',
    );
    final extraHeaders = uri != null
        ? await ProxyAuthSession.instance.signedHeadersFor(
            'GET',
            uri,
            isWebSocket: true,
          )
        : const <String, String>{};
    // Tránh mở socket cũ nếu trong lúc await địa chỉ hoặc generation đã đổi
    if (generation != _connectGeneration || _connectedBaseUrl != baseUrl) {
      return;
    }

    final isProxySigned = extraHeaders.isNotEmpty;
    final builder = io.OptionBuilder()
        // Chỉ WebSocket: không dùng long-polling (transport=polling). Server hỗ trợ WebSocket cho mọi client
        .setTransports(['websocket'])
        .setPath(endpoint.path)
        // Bắt buộc tạo Manager mới (tránh socket_io_client cache Manager cũ mang header/nonce đã hết hạn)
        .enableForceNew()
        .enableForceNewConnection()
        // Chỉ gọi connect() sau khi đã gắn đủ onConnect/onDisconnect/onConnectError & event listeners
        .disableAutoConnect();

    if (isProxySigned) {
      // Tắt auto-reconnect tĩnh của socket_io_client khi đi qua Proxy để mỗi lần nối lại
      // đều ký `X-Muop-Local-Ts` + `X-Muop-Local-Nonce` + `X-Muop-Local-Sig` mới (và refresh token nếu cần).
      builder.disableReconnection().setExtraHeaders(extraHeaders);
    } else {
      builder
          .enableReconnection()
          .setReconnectionDelay(1000)
          .setReconnectionDelayMax(3500);
    }

    final socket = io.io(endpoint.origin, builder.build());
    _socket = socket;

    socket.onConnect((_) {
      if (generation != _connectGeneration) return;
      _connecting = false;
      _proxyRetryCount = 0;
      _proxyReconnectTimer?.cancel();
      _proxyReconnectTimer = null;
      _connected = true;
      _emitStatus(true);
      _connectController.add(null);
    });
    socket.onDisconnect((_) {
      if (generation != _connectGeneration) return;
      _connecting = false;
      _connected = false;
      _emitStatus(false);
      if (isProxySigned) {
        _scheduleProxyReconnect(baseUrl, generation, uri, refreshFirst: false);
      }
    });
    socket.onConnectError((err) {
      if (generation != _connectGeneration) return;
      debugPrint('[SocketGateway] connectError ($baseUrl): $err');
      _connecting = false;
      _connected = false;
      _emitStatus(false);
      if (isProxySigned) {
        _scheduleProxyReconnect(baseUrl, generation, uri, refreshFirst: true);
      }
    });

    for (final event in _events.keys) {
      _attach(event);
    }
    socket.connect();
  }

  void _scheduleProxyReconnect(
    String baseUrl,
    int generation,
    Uri? uri, {
    required bool refreshFirst,
  }) {
    if (generation != _connectGeneration || _connectedBaseUrl != baseUrl) {
      return;
    }
    if (_proxyReconnectTimer != null) return;

    final delayMs = (1000 * (1 << _proxyRetryCount.clamp(0, 3))).clamp(
      1000,
      6000,
    );
    _proxyRetryCount++;
    _proxyReconnectTimer = Timer(Duration(milliseconds: delayMs), () {
      _proxyReconnectTimer = null;
      if (generation != _connectGeneration || _connectedBaseUrl != baseUrl) {
        return;
      }
      unawaited(_reconnectProxyFresh(baseUrl, generation, uri, refreshFirst));
    });
  }

  Future<void> _reconnectProxyFresh(
    String baseUrl,
    int generation,
    Uri? uri,
    bool refreshFirst,
  ) async {
    if (generation != _connectGeneration || _connectedBaseUrl != baseUrl) {
      return;
    }
    _connecting = true;
    // Làm mới Access Token (giới hạn tối đa 1 lần / 20s) nếu lần nối trước bị từ chối
    if (refreshFirst && uri != null) {
      final now = DateTime.now();
      if (_lastProxyRefreshAt == null ||
          now.difference(_lastProxyRefreshAt!) > const Duration(seconds: 20)) {
        _lastProxyRefreshAt = now;
        await ProxyAuthSession.instance.refreshAccessToken(uri);
      }
    }
    if (generation != _connectGeneration || _connectedBaseUrl != baseUrl) {
      return;
    }
    try {
      _socket?.dispose();
    } catch (_) {}
    _socket = null;
    await _connectSigned(baseUrl, generation);
  }

  void _emitStatus(bool connected) {
    if (!_statusController.isClosed) _statusController.add(connected);
  }

  /// Hủy socket hiện tại và kết nối lại (ký mới header nếu đi qua Proxy).
  /// Dùng khi socket phía app vẫn báo đã kết nối nhưng server không nhận được.
  Future<bool> forceReconnect({
    Duration wait = const Duration(seconds: 5),
  }) async {
    final base = _connectedBaseUrl;
    if (base.isEmpty) return false;
    final connected = statusStream
        .firstWhere((c) => c)
        .timeout(wait, onTimeout: () => false);
    connect(base, forceNew: true);
    return connected;
  }

  /// Gửi event tới server (không kèm đối số nếu [data] là null)
  @override
  void emit(String event, [dynamic data]) {
    final socket = _socket;
    if (socket == null || !socket.connected) return;
    if (data == null) {
      socket.emit(event);
    } else {
      socket.emit(event, data);
    }
  }

  /// Gửi event và chờ ack. Ném lỗi nếu chưa kết nối.
  @override
  Future<dynamic> emitWithAck(String event, dynamic data) {
    final socket = _socket;
    if (socket == null || !socket.connected) {
      return Future.error('Chưa kết nối tới server');
    }
    return socket.emitWithAckAsync(event, data);
  }

  void disconnect() {
    final wasConnected = _connected;
    _connectGeneration++;
    _connecting = false;
    _proxyRetryCount = 0;
    _proxyReconnectTimer?.cancel();
    _proxyReconnectTimer = null;
    _connected = false;
    try {
      _socket?.dispose();
    } catch (_) {}
    _socket = null;
    _connectedBaseUrl = '';
    if (wasConnected) {
      _emitStatus(false);
    }
  }
}
