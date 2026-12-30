import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:muop_agent/core/network/rest_client.dart';
import 'package:muop_agent/core/network/socket_gateway.dart';
import 'package:muop_agent/features/asr/domain/asr_entities.dart';
import 'package:muop_agent/features/asr/domain/asr_repository.dart';

class AsrRepositoryImpl implements AsrRepository {
  AsrRepositoryImpl(this._socket);

  final SocketTransport _socket;

  static const Duration _startTimeout = Duration(seconds: 15);
  static const Duration _stopTimeout = Duration(seconds: 15);

  @override
  Stream<AsrStatus> get statusStream => _socket
      .on('asr:status')
      .where((e) => e is Map)
      .map((e) => AsrStatus.fromJson(Map<String, dynamic>.from(e as Map)));

  @override
  Stream<AsrPartialEvent> get partialStream => _socket
      .on('asr:partial')
      .where((e) => e is Map)
      .map((e) => AsrPartialEvent.fromJson(Map<String, dynamic>.from(e as Map)));

  @override
  Stream<AsrFinalEvent> get finalStream => _socket
      .on('asr:final')
      .where((e) => e is Map)
      .map((e) => AsrFinalEvent.fromJson(Map<String, dynamic>.from(e as Map)));

  @override
  Future<AsrStatus?> fetchStatus(String serverAddress) async {
    if (serverAddress.trim().isEmpty) return null;
    final json = await restGetJson(serverAddress, '/api/asr/status');
    if (json == null) return null;
    return AsrStatus.fromJson(json);
  }

  @override
  Future<({bool ok, String error, AsrStatus? status})> downloadModel(
    String serverAddress, {
    String? language,
  }) async {
    try {
      final (code, body) = await restRequest(
        serverAddress,
        'POST',
        '/api/asr/download',
        body: {if (language != null && language.isNotEmpty) 'language': language},
        timeout: const Duration(seconds: 20),
      );
      final rawStatus = body['status'];
      final status = rawStatus is Map
          ? AsrStatus.fromJson(Map<String, dynamic>.from(rawStatus))
          : null;
      final ok = code == 200 && body['ok'] == true;
      final error = (body['error'] as String?) ??
          (ok ? '' : 'Không bắt đầu tải mô hình được (mã $code).');
      return (ok: ok, error: error, status: status);
    } catch (e) {
      return (
        ok: false,
        error: 'Không kết nối được tới máy chủ để tải mô hình: $e',
        status: null,
      );
    }
  }

  @override
  Future<({bool ok, String error, AsrStatus? status})> setLanguage(
    String serverAddress,
    String language,
  ) async {
    try {
      final (code, body) = await restRequest(
        serverAddress,
        'POST',
        '/api/asr/language',
        body: {'language': language},
      );
      final rawStatus = body['status'];
      final status = rawStatus is Map
          ? AsrStatus.fromJson(Map<String, dynamic>.from(rawStatus))
          : null;
      final ok = code == 200 && body['ok'] == true;
      final error = (body['error'] as String?) ??
          (ok ? '' : 'Không đổi được ngôn ngữ giọng nói (mã $code).');
      return (ok: ok, error: error, status: status);
    } catch (e) {
      return (
        ok: false,
        error: 'Không đổi được ngôn ngữ giọng nói: $e',
        status: null,
      );
    }
  }

  @override
  Future<AsrStartResult> startSession({String? language}) async {
    if (!_socket.connected) {
      return const AsrStartResult(
        ok: false,
        errorCode: 'disconnected',
        error: 'Chưa kết nối tới máy chủ.',
      );
    }
    try {
      final raw = await _socket
          .emitWithAck('asr:start', {
            if (language != null && language.isNotEmpty) 'language': language,
          })
          .timeout(_startTimeout);
      final map = _unwrapAckMap(raw);
      if (map == null) {
        return const AsrStartResult(
          ok: false,
          errorCode: 'invalid_response',
          error: 'Phản hồi khởi tạo micro từ máy chủ không hợp lệ.',
        );
      }
      final rawStatus = map['status'];
      final status = rawStatus is Map
          ? AsrStatus.fromJson(Map<String, dynamic>.from(rawStatus))
          : null;
      return AsrStartResult(
        ok: map['ok'] == true,
        sessionId: (map['sessionId'] as String?) ?? '',
        language: (map['language'] as String?) ?? 'vi',
        sampleRate: (map['sampleRate'] as num?)?.toInt() ?? 16000,
        errorCode: (map['errorCode'] as String?) ?? '',
        error: (map['error'] as String?) ?? '',
        status: status,
      );
    } on TimeoutException {
      return const AsrStartResult(
        ok: false,
        errorCode: 'timeout',
        error: 'Quá thời gian khởi tạo phiên TinyASR trên máy chủ.',
      );
    } catch (e) {
      return AsrStartResult(
        ok: false,
        errorCode: 'socket_error',
        error: 'Không khởi tạo được phiên nhận dạng giọng nói: $e',
      );
    }
  }

  @override
  void sendAudioChunk(String sessionId, Uint8List pcm16Bytes) {
    if (sessionId.isEmpty || pcm16Bytes.isEmpty || !_socket.connected) return;
    _socket.emit('asr:audio', {
      'sessionId': sessionId,
      'pcm16Base64': base64Encode(pcm16Bytes),
    });
  }

  @override
  Future<AsrStopResult> stopSession(String sessionId) async {
    if (sessionId.isEmpty) {
      return const AsrStopResult(ok: true, text: '');
    }
    if (!_socket.connected) {
      return const AsrStopResult(
        ok: false,
        error: 'Mất kết nối máy chủ trước khi hoàn tất nhận dạng.',
      );
    }
    try {
      final raw = await _socket
          .emitWithAck('asr:stop', {'sessionId': sessionId})
          .timeout(_stopTimeout);
      final map = _unwrapAckMap(raw);
      if (map == null) {
        return const AsrStopResult(
          ok: false,
          error: 'Không nhận được kết quả cuối từ TinyASR.',
        );
      }
      return AsrStopResult(
        ok: map['ok'] == true,
        sessionId: (map['sessionId'] as String?) ?? sessionId,
        text: (map['text'] as String?) ?? '',
        error: (map['error'] as String?) ?? '',
      );
    } on TimeoutException {
      return const AsrStopResult(
        ok: false,
        error: 'Quá thời gian hoàn tất nhận dạng giọng nói.',
      );
    } catch (e) {
      return AsrStopResult(
        ok: false,
        error: 'Lỗi khi kết thúc nhận dạng giọng nói: $e',
      );
    }
  }

  @override
  void cancelSession(String sessionId) {
    if (sessionId.isEmpty || !_socket.connected) return;
    _socket.emit('asr:cancel', {'sessionId': sessionId});
  }

  static Map<String, dynamic>? _unwrapAckMap(dynamic raw) {
    if (raw is Map) return Map<String, dynamic>.from(raw);
    if (raw is List && raw.isNotEmpty && raw.first is Map) {
      return Map<String, dynamic>.from(raw.first as Map);
    }
    return null;
  }
}
