import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:http/http.dart' as http;

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/proxy_auth_session.dart';
import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/screen/data/local_ips_stub.dart'
    if (dart.library.io) 'package:muop_agent/features/screen/data/local_ips_io.dart';
import 'package:muop_agent/features/screen/data/multipart_frame_parser.dart';
import 'package:muop_agent/features/screen/data/tile_stream_parser.dart';
import 'package:muop_agent/features/screen/domain/remote_key_map.dart';
import 'package:muop_agent/features/screen/domain/screen_entities.dart';
import 'package:muop_agent/features/screen/domain/screen_repository.dart';

/// Thời gian server giữ một yêu cầu khung khi chưa có khung mới (ms, dùng cho fallback long-poll)
const _frameWaitMs = 2500;

/// Thời gian chờ mở kết nối luồng MJPEG
const _streamConnectTimeout = Duration(seconds: 8);

/// Thời gian chờ bật quyền điều khiển (portal Linux có thể đợi người dùng xác nhận trên máy chủ)
const _enableControlTimeout = Duration(seconds: 185);

/// Thời gian chờ xin cấp phép dùng chuột (đủ chờ hộp thoại Zenity 60 giây trên máy chủ)
const _authorizePointerTimeout = Duration(seconds: 70);

/// Thời gian chờ ack khi gửi lô phím bí mật qua socket `screen:secret-input`
const _secretInputTimeout = Duration(seconds: 18);

/// Nghỉ trước khi thử lại khi mất kết nối; tăng dần tới mức trần
const _retryBase = Duration(milliseconds: 600);
const _retryMax = Duration(seconds: 6);

class ScreenRepositoryImpl
    implements ScreenRepository, ScreenSecretInputRepository {
  /// [baseUrlOf] mặc định là địa chỉ server đang kết nối; test truyền địa chỉ giả.
  /// [preferStream] ưu tiên luồng đẩy `/api/screen/stream` trên nền tảng native (`!kIsWeb`).
  ScreenRepositoryImpl(
    SocketGateway gateway, {
    String Function()? baseUrlOf,
    Future<List<String>> Function()? localIpsOf,
    bool? preferStream,
  }) : this._internal(
         gateway,
         baseUrlOf ?? (() => gateway.connectedBaseUrl),
         localIpsOf ?? readLocalIpAddresses,
         preferStream ?? !kIsWeb,
       );

  ScreenRepositoryImpl._internal(
    this._gateway,
    this._baseUrlOf,
    this._localIpsOf,
    this._preferStream,
  ) {
    _gatewaySubs.add(
      _gateway.on('screen:status').listen((data) {
        if (data is! Map) return;
        _emitStatus(ScreenStatus.fromJson(Map<String, dynamic>.from(data)));
      }),
    );
    _gatewaySubs.add(
      _gateway.on('screen:remote-info').listen((data) {
        if (data is! Map) return;
        final value = data['isRemoteClient'];
        if (value is bool) {
          _isRemoteClient = value;
          if (!_remoteController.isClosed) _remoteController.add(value);
        }
      }),
    );
    _gatewaySubs.add(
      _gateway.on('screen:input-blocked').listen((data) {
        final raw = data is List && data.isNotEmpty ? data.first : data;
        if (raw is! Map) return;
        final event = PointerBlockedEvent.fromJson(
          Map<String, dynamic>.from(raw),
        );
        if (!_inputBlockedController.isClosed) {
          _inputBlockedController.add(event);
        }
      }),
    );
    // Khi đổi kết nối / kết nối lại: xoá cờ cũ để hỏi lại trạng thái từ máy mới
    _gatewaySubs.add(
      _gateway.connectEvents.listen((_) {
        _isRemoteClient = null;
        refresh();
      }),
    );
  }

  final SocketGateway _gateway;
  final String Function() _baseUrlOf;
  final Future<List<String>> Function() _localIpsOf;
  final bool _preferStream;
  final List<StreamSubscription<dynamic>> _gatewaySubs = [];
  ScreenStatus _current = const ScreenStatus();
  bool? _isRemoteClient;

  final StreamController<ScreenStatus> _controller =
      StreamController<ScreenStatus>.broadcast();
  final StreamController<bool> _remoteController =
      StreamController<bool>.broadcast();
  final StreamController<PointerBlockedEvent> _inputBlockedController =
      StreamController<PointerBlockedEvent>.broadcast();

  void _emitStatus(ScreenStatus status) {
    _current = status;
    if (!_controller.isClosed) _controller.add(status);
  }

  @override
  void refresh() => _gateway.emit('request-screen-status');

  @override
  ScreenStatus get current => _current;

  @override
  Stream<ScreenStatus> get statusStream => _controller.stream;

  @override
  bool? get isRemoteClient => _isRemoteClient;

  @override
  Stream<bool> get remoteClientStream => _remoteController.stream;

  @override
  Stream<PointerBlockedEvent> get inputBlockedStream =>
      _inputBlockedController.stream;

  @override
  Future<List<String>> localIpAddresses() => _localIpsOf();

  @override
  void sendInput(RemoteInputEvent event) {
    _gateway.emit('screen:input', event.toJson());
  }

  @override
  Future<ScreenStatus> sendSecretInput(
    List<Map<String, dynamic>> events, {
    bool secret = true,
  }) async {
    final base = _baseUrlOf();
    if (base.isEmpty) {
      throw StateError('Chưa kết nối tới máy chủ.');
    }
    if (events.isEmpty) {
      throw StateError('Chưa có sự kiện bàn phím để gửi.');
    }
    String? opError;
    try {
      // Chỉ gửi mã khi máy đang khóa và có kênh nhập đã cấp quyền.
      final check = await _gateway
          .emitWithAck('screen:unlock-check', const <String, dynamic>{})
          .timeout(const Duration(seconds: 5));
      if (check is! Map) {
        opError = 'Phản hồi gửi mã mở khóa từ máy chủ không hợp lệ.';
      } else if (check['ok'] != true) {
        final reason = '${check['error'] ?? ''}'.trim();
        opError = reason.isEmpty ? 'Máy chủ chưa sẵn sàng để mở khóa.' : reason;
      } else if (base != _baseUrlOf()) {
        opError = 'Máy chủ đã thay đổi. Không gửi mã.';
      } else {
        final ack = await _gateway
            .emitWithAck('screen:secret-input', <String, dynamic>{
              'events': events,
            })
            .timeout(_secretInputTimeout);
        if (ack is! Map || ack['ok'] != true || ack['unlocked'] != true) {
          final reason = ack is Map ? '${ack['error'] ?? ''}'.trim() : '';
          opError = reason.isEmpty
              ? 'Chưa xác nhận được máy chủ đã mở khóa.'
              : reason;
        }
      }
    } on TimeoutException {
      opError = 'Máy chủ không phản hồi. Có thể máy chủ đang chạy bản cũ chưa hỗ trợ nhập mã mở khóa, hãy cập nhật máy chủ.';
    } catch (_) {
      // Tuyệt đối không đưa nội dung ngoại lệ thô ra UI vì có thể liên quan payload nhạy cảm
      opError = 'Không kết nối được tới máy chủ để gửi mã mở khóa.';
    }
    // Đối soát trạng thái thật từ máy chủ sau thao tác (quy tắc 00.4 & 00.5)
    try {
      final latest = await fetchStatus();
      if (opError != null) {
        throw StateError(opError);
      }
      return latest;
    } catch (e) {
      if (opError != null) throw StateError(opError);
      rethrow;
    }
  }

  @override
  Future<ScreenStatus> fetchStatus() async {
    final base = _baseUrlOf();
    if (base.isEmpty) return _current;
    final reply = await httpRequest(
      'GET',
      Uri.parse('${normalizeBaseUrl(base)}/api/screen/status'),
      timeout: const Duration(seconds: 8),
    );
    if (reply.status != 200) {
      throw StateError(
        'Không lấy được trạng thái màn hình (HTTP ${reply.status}).',
      );
    }
    final decoded = jsonDecode(reply.text);
    if (decoded is! Map) {
      throw StateError('Phản hồi trạng thái màn hình không hợp lệ.');
    }
    final status = ScreenStatus.fromJson(Map<String, dynamic>.from(decoded));
    _emitStatus(status);
    return status;
  }

  @override
  Future<PointerAuthResult> authorizePointer({String reason = ''}) async {
    final base = _baseUrlOf();
    if (base.isEmpty) {
      return PointerAuthResult.failure('Chưa kết nối tới máy chủ.');
    }
    try {
      final reply = await httpRequest(
        'POST',
        Uri.parse('${normalizeBaseUrl(base)}/api/screen/authorize-pointer'),
        json: reason.trim().isEmpty
            ? const <String, dynamic>{}
            : {'reason': reason.trim()},
        timeout: _authorizePointerTimeout,
      );
      Map<String, dynamic>? body;
      if (reply.text.trim().isNotEmpty) {
        try {
          final decoded = jsonDecode(reply.text);
          if (decoded is Map) {
            body = Map<String, dynamic>.from(decoded);
          }
        } catch (_) {}
      }
      if (body != null) {
        final parsed = PointerAuthResult.fromJson(body);
        if (reply.status >= 400 && parsed.ok) {
          return PointerAuthResult.failure(
            parsed.error.isNotEmpty
                ? parsed.error
                : 'Không thể cấp phép dùng chuột (HTTP ${reply.status}).',
            policy: parsed.policy,
          );
        }
        if (!parsed.ok && parsed.error.isEmpty) {
          return PointerAuthResult.failure(
            'Không được cấp phép dùng chuột.',
            policy: parsed.policy,
          );
        }
        return parsed;
      }
      return PointerAuthResult.failure(
        'Không thể cấp phép dùng chuột (HTTP ${reply.status}).',
      );
    } on TimeoutException {
      return PointerAuthResult.failure(
        'Hết thời gian chờ xác nhận dùng chuột trên máy chủ.',
      );
    } catch (_) {
      return PointerAuthResult.failure(
        'Không kết nối được máy chủ để xin quyền dùng chuột.',
      );
    }
  }

  @override
  Future<ScreenStatus> enableControl() async {
    String? ackError;
    try {
      final ack = await _gateway
          .emitWithAck('screen:enable-control', const <String, dynamic>{})
          .timeout(_enableControlTimeout);
      if (ack is Map) {
        final rawStatus = ack['status'];
        if (rawStatus is Map) {
          _emitStatus(
            ScreenStatus.fromJson(Map<String, dynamic>.from(rawStatus)),
          );
        }
        final ok = ack['ok'] == true;
        final err = '${ack['error'] ?? ''}'.trim();
        if (!ok && err.isNotEmpty) {
          ackError = err;
        }
      }
    } on TimeoutException {
      ackError = 'Hết thời gian chờ bật quyền điều khiển từ xa trên máy chủ.';
    } catch (e) {
      ackError = '$e';
    }
    // Đối soát trạng thái thật từ máy chủ sau thao tác (quy tắc 00.4)
    try {
      final latest = await fetchStatus();
      if (ackError != null && !latest.controlAvailable) {
        throw StateError(ackError);
      }
      return latest;
    } catch (e) {
      if (ackError != null) throw StateError(ackError);
      rethrow;
    }
  }

  @override
  Future<ScreenStatus> selectScreen(int index) async {
    final base = _baseUrlOf();
    if (base.isEmpty) {
      throw StateError('Chưa kết nối tới máy chủ.');
    }
    String? opError;
    var serverRejected = false;
    try {
      final reply = await httpRequest(
        'POST',
        Uri.parse('${normalizeBaseUrl(base)}/api/screen/select'),
        json: {'index': index},
        timeout: const Duration(seconds: 15),
      );
      Map<String, dynamic>? decoded;
      if (reply.text.trim().isNotEmpty) {
        try {
          final raw = jsonDecode(reply.text);
          if (raw is Map) {
            decoded = Map<String, dynamic>.from(raw);
          }
        } catch (_) {}
      }
      if (decoded != null && decoded['status'] is Map) {
        _emitStatus(
          ScreenStatus.fromJson(Map<String, dynamic>.from(decoded['status'])),
        );
      }
      if (reply.status != 200) {
        final err = '${decoded?['error'] ?? ''}'.trim();
        serverRejected = true;
        opError = err.isNotEmpty
            ? err
            : 'Không đổi được màn hình (HTTP ${reply.status}).';
      } else if (decoded != null && decoded['ok'] != true) {
        final err = '${decoded['error'] ?? ''}'.trim();
        serverRejected = true;
        opError = err.isEmpty ? 'Không đổi được màn hình.' : err;
      }
    } on TimeoutException {
      opError = 'Hết thời gian chờ chuyển màn hình trên máy chủ.';
    } catch (e) {
      opError = '$e';
    }
    // Đối soát trạng thái thật từ máy chủ (quy tắc 00.4)
    try {
      final latest = await fetchStatus();
      final switched =
          latest.streaming &&
          !latest.isWindowSource &&
          latest.activeScreen == index;
      if (opError != null && (serverRejected || !switched)) {
        throw StateError(opError);
      }
      return latest;
    } catch (e) {
      if (opError != null) throw StateError(opError);
      rethrow;
    }
  }

  @override
  Future<ScreenWindowList> fetchWindows() async {
    final base = _baseUrlOf();
    if (base.isEmpty) {
      throw StateError('Chưa kết nối tới máy chủ.');
    }
    try {
      final reply = await httpRequest(
        'GET',
        Uri.parse('${normalizeBaseUrl(base)}/api/screen/windows'),
        timeout: const Duration(seconds: 15),
      );
      if (reply.status != 200) {
        throw StateError(
          'Không lấy được danh sách cửa sổ (HTTP ${reply.status}).',
        );
      }
      final decoded = jsonDecode(reply.text);
      if (decoded is! Map) {
        throw StateError('Phản hồi danh sách cửa sổ không hợp lệ.');
      }
      return ScreenWindowList.fromJson(Map<String, dynamic>.from(decoded));
    } on TimeoutException {
      throw StateError('Hết thời gian chờ danh sách cửa sổ từ máy chủ.');
    }
  }

  @override
  Future<ScreenStatus> selectWindow(int id) async {
    final base = _baseUrlOf();
    if (base.isEmpty) {
      throw StateError('Chưa kết nối tới máy chủ.');
    }
    String? opError;
    try {
      final reply = await httpRequest(
        'POST',
        Uri.parse('${normalizeBaseUrl(base)}/api/screen/select'),
        json: {'windowId': id},
        timeout: const Duration(seconds: 30),
      );
      if (reply.status != 200) {
        opError = 'Không chọn được cửa sổ (HTTP ${reply.status}).';
      } else {
        final decoded = jsonDecode(reply.text);
        if (decoded is Map) {
          if (decoded['status'] is Map) {
            _emitStatus(
              ScreenStatus.fromJson(
                Map<String, dynamic>.from(decoded['status']),
              ),
            );
          }
          if (decoded['ok'] != true) {
            final err = '${decoded['error'] ?? ''}'.trim();
            opError = err.isEmpty ? 'Không chọn được cửa sổ.' : err;
          }
        }
      }
    } on TimeoutException {
      opError = 'Hết thời gian chờ máy chủ chuyển sang cửa sổ.';
    } catch (e) {
      opError = '$e';
    }
    // Đối soát trạng thái thật từ máy chủ (quy tắc 00.4)
    try {
      final latest = await fetchStatus();
      final switched = latest.isWindowSource && latest.activeWindow?.id == id;
      if (opError != null && !switched) throw StateError(opError);
      return latest;
    } catch (e) {
      if (opError != null) throw StateError(opError);
      rethrow;
    }
  }

  @override
  Future<ScreenStatus> stopScreen() async {
    final base = _baseUrlOf();
    if (base.isEmpty) {
      throw StateError('Chưa kết nối tới máy chủ.');
    }
    String? opError;
    try {
      final reply = await httpRequest(
        'POST',
        Uri.parse('${normalizeBaseUrl(base)}/api/screen/stop'),
        timeout: const Duration(seconds: 15),
      );
      if (reply.status != 200) {
        opError = 'Không dừng được luồng màn hình (HTTP ${reply.status}).';
      } else {
        final decoded = jsonDecode(reply.text);
        if (decoded is Map && decoded['status'] is Map) {
          _emitStatus(
            ScreenStatus.fromJson(Map<String, dynamic>.from(decoded['status'])),
          );
        }
      }
    } on TimeoutException {
      opError = 'Hết thời gian chờ dừng chia sẻ màn hình trên máy chủ.';
    } catch (e) {
      opError = '$e';
    }
    try {
      final latest = await fetchStatus();
      if (opError != null && (latest.streaming || latest.starting)) {
        throw StateError(opError);
      }
      return latest;
    } catch (e) {
      if (opError != null) throw StateError(opError);
      rethrow;
    }
  }

  @override
  Stream<ScreenTileUpdate> watchTileStream() {
    if (!_preferStream) {
      return _framesAsFullTiles(watchFrames());
    }
    final out = StreamController<ScreenTileUpdate>();
    var stopped = false;
    http.Client? activeClient;
    StreamSubscription<ScreenTileUpdate>? fallbackSub;
    out.onCancel = () {
      stopped = true;
      activeClient?.close();
      activeClient = null;
      fallbackSub?.cancel();
      fallbackSub = null;
    };
    bool isStopped() => stopped || out.isClosed;
    unawaited(
      _streamTiles(
        out,
        isStopped,
        onClient: (c) => activeClient = c,
        onFallback: () {
          if (isStopped()) return;
          fallbackSub = _framesAsFullTiles(watchFrames()).listen(
            (u) {
              if (!isStopped()) out.add(u);
            },
            onDone: () {
              if (!out.isClosed) out.close();
            },
          );
        },
      ),
    );
    return out.stream;
  }

  Stream<ScreenTileUpdate> _framesAsFullTiles(Stream<ScreenFrame> frames) {
    return frames.map((f) {
      final dims = parseJpegDimensions(f.jpeg);
      final w = dims?.width ?? _current.width;
      final h = dims?.height ?? _current.height;
      return ScreenTileUpdate(
        seq: f.seq,
        width: w,
        height: h,
        isFull: true,
        tiles: [ScreenTile(x: 0, y: 0, width: w, height: h, jpeg: f.jpeg)],
      );
    });
  }

  /// Luồng nhị phân cập nhật ô bẩn 1080p (`GET /api/screen/tiles`).
  /// Nếu server cũ chưa có route này (404 hoặc không phải `application/octet-stream`), lùi sang `watchFrames()`.
  Future<void> _streamTiles(
    StreamController<ScreenTileUpdate> out,
    bool Function() stop, {
    required void Function(http.Client? client) onClient,
    required void Function() onFallback,
  }) async {
    var failures = 0;
    while (!stop()) {
      final base = _baseUrlOf();
      if (base.isEmpty) {
        await Future<void>.delayed(_retryBase);
        continue;
      }
      final client = http.Client();
      onClient(client);
      try {
        final uri = Uri.parse('${normalizeBaseUrl(base)}/api/screen/tiles');
        var req = http.Request('GET', uri);
        req.headers.addAll(
          await ProxyAuthSession.instance.signedHeadersFor('GET', uri),
        );
        var response = await client.send(req).timeout(_streamConnectTimeout);
        if (response.statusCode == 401) {
          await response.stream.drain<void>();
          if (await ProxyAuthSession.instance.refreshAccessToken(uri)) {
            req = http.Request('GET', uri);
            req.headers.addAll(
              await ProxyAuthSession.instance.signedHeadersFor('GET', uri),
            );
            response = await client.send(req).timeout(_streamConnectTimeout);
          }
        }
        if (response.statusCode == 403) {
          final errText = await response.stream.bytesToString();
          ProxyAuthSession.instance.inspectPairingError(uri, 403, errText);
          throw StateError('HTTP 403');
        }
        final contentType = (response.headers['content-type'] ?? '')
            .toLowerCase();
        if (response.statusCode == 404 ||
            (response.statusCode == 200 &&
                !contentType.contains('application/octet-stream'))) {
          client.close();
          onClient(null);
          onFallback();
          return;
        }
        if (response.statusCode != 200) {
          throw StateError('HTTP ${response.statusCode}');
        }
        failures = 0;
        final parser = TileStreamParser();
        await for (final chunk in response.stream) {
          if (stop()) break;
          final updates = parser.push(chunk);
          for (final u in updates) {
            if (!stop()) out.add(u);
          }
        }
      } catch (_) {
        if (stop()) break;
        failures++;
        final wait = _retryBase * (1 << (failures - 1).clamp(0, 3));
        await Future<void>.delayed(wait > _retryMax ? _retryMax : wait);
      } finally {
        client.close();
        onClient(null);
      }
    }
    if (!out.isClosed) await out.close();
  }

  @override
  Stream<ScreenFrame> watchFrames() {
    final out = StreamController<ScreenFrame>();
    var stopped = false;
    http.Client? activeStreamClient;
    out.onCancel = () {
      stopped = true;
      activeStreamClient?.close();
      activeStreamClient = null;
    };
    bool isStopped() => stopped || out.isClosed;
    if (_preferStream) {
      unawaited(
        _streamFrames(out, isStopped, onClient: (c) => activeStreamClient = c),
      );
    } else {
      unawaited(_pollFrames(out, isStopped));
    }
    return out.stream;
  }

  /// Luồng đẩy liên tục (`GET /api/screen/stream`, `multipart/x-mixed-replace`):
  /// giữ một kết nối TCP duy nhất, không mất RTT hỏi từng khung. Nếu server cũ chưa có route này
  /// (404 hoặc không trả `multipart/x-mixed-replace`) thì tự lùi sang `_pollFrames`.
  Future<void> _streamFrames(
    StreamController<ScreenFrame> out,
    bool Function() stop, {
    required void Function(http.Client? client) onClient,
  }) async {
    var failures = 0;
    while (!stop()) {
      final base = _baseUrlOf();
      if (base.isEmpty) {
        await Future<void>.delayed(_retryBase);
        continue;
      }
      final client = http.Client();
      onClient(client);
      try {
        final uri = Uri.parse('${normalizeBaseUrl(base)}/api/screen/stream');
        var req = http.Request('GET', uri);
        req.headers.addAll(
          await ProxyAuthSession.instance.signedHeadersFor('GET', uri),
        );
        var response = await client.send(req).timeout(_streamConnectTimeout);
        if (response.statusCode == 401) {
          await response.stream.drain<void>();
          if (await ProxyAuthSession.instance.refreshAccessToken(uri)) {
            req = http.Request('GET', uri);
            req.headers.addAll(
              await ProxyAuthSession.instance.signedHeadersFor('GET', uri),
            );
            response = await client.send(req).timeout(_streamConnectTimeout);
          }
        }
        if (response.statusCode == 403) {
          final errText = await response.stream.bytesToString();
          ProxyAuthSession.instance.inspectPairingError(uri, 403, errText);
          throw StateError('HTTP 403');
        }
        final contentType = (response.headers['content-type'] ?? '')
            .toLowerCase();
        if (response.statusCode == 404 ||
            (response.statusCode == 200 &&
                !contentType.contains('multipart/x-mixed-replace'))) {
          client.close();
          onClient(null);
          await _pollFrames(out, stop);
          return;
        }
        if (response.statusCode != 200) {
          throw StateError('HTTP ${response.statusCode}');
        }
        failures = 0;
        final parser = MultipartFrameParser();
        await for (final chunk in response.stream) {
          if (stop()) break;
          final frames = parser.push(chunk);
          // Nếu một gói TCP gom nhiều khung (mạng vừa nghẽn), chỉ đẩy khung mới nhất để giảm độ trễ
          if (frames.isNotEmpty && !stop()) {
            out.add(frames.last);
          }
        }
      } catch (_) {
        if (stop()) break;
        failures++;
        final wait = _retryBase * (1 << (failures - 1).clamp(0, 3));
        await Future<void>.delayed(wait > _retryMax ? _retryMax : wait);
      } finally {
        client.close();
        onClient(null);
      }
    }
    if (!out.isClosed) await out.close();
  }

  /// Vòng lấy khung dự phòng (dùng cho Web hoặc server cũ chưa có `/api/screen/stream`).
  Future<void> _pollFrames(
    StreamController<ScreenFrame> out,
    bool Function() stop,
  ) async {
    var after = 0;
    var failures = 0;
    while (!stop()) {
      final base = _baseUrlOf();
      if (base.isEmpty) {
        await Future<void>.delayed(_retryBase);
        continue;
      }
      try {
        final reply = await httpRequest(
          'GET',
          Uri.parse(
            '${normalizeBaseUrl(base)}/api/screen/frame?after=$after&wait=$_frameWaitMs',
          ),
          timeout: const Duration(milliseconds: _frameWaitMs + 5000),
        );
        failures = 0;
        if (reply.status == 200) {
          final seq =
              int.tryParse(reply.headers['x-frame-seq'] ?? '') ?? after + 1;
          after = seq;
          if (!stop()) out.add(ScreenFrame(seq: seq, jpeg: reply.bytes));
        } else if (reply.status != 204) {
          throw StateError('HTTP ${reply.status}');
        }
      } catch (_) {
        failures++;
        final wait = _retryBase * (1 << (failures - 1).clamp(0, 3));
        await Future<void>.delayed(wait > _retryMax ? _retryMax : wait);
      }
    }
    if (!out.isClosed) await out.close();
  }

  @override
  String viewerUrl(String serverViewerUrl) {
    final served = Uri.tryParse(serverViewerUrl);
    final base = _baseUrlOf();
    if (served == null || served.host.isEmpty) return serverViewerUrl;
    if (base.isEmpty) return serverViewerUrl;
    final app = Uri.tryParse(normalizeBaseUrl(base));
    final host = app?.host ?? '';
    if (host.isEmpty) return serverViewerUrl;
    return served.replace(host: host).toString();
  }
}
