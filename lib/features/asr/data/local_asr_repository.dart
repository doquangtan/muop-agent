import 'dart:async';
import 'dart:typed_data';

import 'package:muop_agent/features/asr/data/local_asr_isolate.dart';
import 'package:muop_agent/features/asr/data/local_asr_model_store.dart';
import 'package:muop_agent/features/asr/domain/asr_entities.dart';
import 'package:muop_agent/features/asr/domain/asr_execution_mode.dart';
import 'package:muop_agent/features/asr/domain/asr_repository.dart';

/// TinyASR chạy ngay trên thiết bị (FFI + Isolate), không đi qua Socket.IO.
class LocalAsrRepository implements AsrRepository {
  LocalAsrRepository({LocalAsrModelStore? store, LocalAsrIsolate? isolate})
    : _store = store ?? LocalAsrModelStore(),
      _isolate = isolate ?? LocalAsrIsolate();

  final LocalAsrModelStore _store;
  final LocalAsrIsolate _isolate;
  final StreamController<AsrStatus> _status =
      StreamController<AsrStatus>.broadcast();

  bool _downloading = false;
  String _downloadLanguage = '';
  String _downloadStage = '';
  double _downloadProgress = 0.0;
  int _downloadedBytes = 0;
  int _totalBytes = 0;
  String _downloadError = '';

  String _activeSessionId = '';

  /// `true` nếu thiết bị có hệ thống tệp và nạp được thư viện native TinyASR.
  bool get isLocalSupported => _store.isSupported && _isolate.isSupported;

  @override
  Stream<AsrStatus> get statusStream => _status.stream;

  @override
  Stream<AsrPartialEvent> get partialStream => _isolate.partialStream;

  @override
  Stream<AsrFinalEvent> get finalStream => _isolate.finalStream;

  Future<AsrStatus> _buildStatus() => _store.buildStatus(
    downloading: _downloading,
    downloadLanguage: _downloadLanguage,
    downloadStage: _downloadStage,
    downloadProgress: _downloadProgress,
    downloadedBytes: _downloadedBytes,
    totalBytes: _totalBytes,
    error: _downloadError,
  );

  Future<AsrStatus> _publishStatus() async {
    final status = await _buildStatus();
    if (!_status.isClosed) _status.add(status);
    return status;
  }

  @override
  Future<AsrStatus?> fetchStatus(String serverAddress) async {
    try {
      return await _buildStatus();
    } catch (_) {
      return null;
    }
  }

  @override
  Future<({bool ok, String error, AsrStatus? status})> downloadModel(
    String serverAddress, {
    String? language,
  }) async {
    if (!_store.isSupported) {
      return (
        ok: false,
        error: 'TinyASR cục bộ không hỗ trợ trên nền tảng này.',
        status: null,
      );
    }
    if (_downloading) {
      return (
        ok: false,
        error: 'Đang tải mô hình, vui lòng đợi tải xong.',
        status: await _buildStatus(),
      );
    }
    final code = (language == null || language.isEmpty)
        ? await _store.loadPreferredLanguage()
        : language;
    if (findLocalAsrModel(code) == null) {
      return (
        ok: false,
        error: 'Ngôn ngữ TinyASR "$code" không được hỗ trợ.',
        status: null,
      );
    }

    _downloading = true;
    _downloadLanguage = code;
    _downloadStage = 'starting';
    _downloadProgress = 0.0;
    _downloadedBytes = 0;
    _totalBytes = 0;
    _downloadError = '';
    final status = await _publishStatus();
    // Giống máy chủ: trả về ngay, tiến độ và lỗi đi qua `statusStream`.
    unawaited(_runDownload(code, serverAddress));
    return (ok: true, error: '', status: status);
  }

  Future<void> _runDownload(String code, String serverAddress) async {
    try {
      await _store.ensureModelDownloaded(
        language: code,
        serverAddress: serverAddress,
        onProgress: (stage, progress, downloaded, total) {
          _downloadStage = stage;
          _downloadProgress = progress;
          _downloadedBytes = downloaded;
          _totalBytes = total;
          unawaited(_publishStatus());
        },
      );
    } catch (e) {
      _downloadError = 'Không tải được mô hình TinyASR: $e';
    } finally {
      _downloading = false;
      _downloadStage = '';
      await _publishStatus();
    }
  }

  @override
  Future<({bool ok, String error, AsrStatus? status})> setLanguage(
    String serverAddress,
    String language,
  ) async {
    try {
      await _store.savePreferredLanguage(language);
    } catch (e) {
      return (
        ok: false,
        error: 'Không đổi được ngôn ngữ giọng nói: $e',
        status: await fetchStatus(serverAddress),
      );
    }
    final status = await _publishStatus();
    return (ok: true, error: '', status: status);
  }

  @override
  Future<AsrStartResult> startSession({String? language}) async {
    final code = (language == null || language.isEmpty)
        ? await _store.loadPreferredLanguage()
        : language;
    final status = await _buildStatus();

    if (!isLocalSupported) {
      return AsrStartResult(
        ok: false,
        language: code,
        errorCode: 'native_unavailable',
        error: 'Thiết bị này không chạy được TinyASR cục bộ.',
        status: status,
      );
    }
    if (_downloading) {
      return AsrStartResult(
        ok: false,
        language: code,
        errorCode: 'model_downloading',
        error: 'Đang tải mô hình giọng nói, vui lòng đợi tải xong.',
        status: status,
      );
    }
    final paths = await _store.resolveInstalledPaths(code);
    if (paths == null) {
      return AsrStartResult(
        ok: false,
        language: code,
        errorCode: 'model_not_installed',
        error: 'Mô hình giọng nói "$code" chưa được cài trên thiết bị.',
        status: status,
      );
    }

    // Mỗi lần chỉ một phiên cục bộ: hủy phiên cũ chưa chốt (nếu còn).
    if (_activeSessionId.isNotEmpty) {
      _isolate.cancelSession(_activeSessionId);
      _activeSessionId = '';
    }
    final result = await _isolate.startSession(
      asrPath: paths.asrPath,
      vadPath: paths.vadPath,
      language: code,
    );
    if (result.ok) _activeSessionId = result.sessionId;
    return AsrStartResult(
      ok: result.ok,
      sessionId: result.sessionId,
      language: result.language,
      sampleRate: result.sampleRate,
      errorCode: result.errorCode,
      error: result.error,
      status: status,
    );
  }

  @override
  void sendAudioChunk(String sessionId, Uint8List pcm16Bytes) =>
      _isolate.pushPcm16(sessionId, pcm16Bytes);

  @override
  Future<AsrStopResult> stopSession(String sessionId) async {
    if (sessionId == _activeSessionId) _activeSessionId = '';
    return _isolate.stopSession(sessionId);
  }

  @override
  void cancelSession(String sessionId) {
    if (sessionId == _activeSessionId) _activeSessionId = '';
    _isolate.cancelSession(sessionId);
  }

  /// Giải phóng Isolate và model (gọi khi app đóng, hiếm khi cần).
  Future<void> dispose() async {
    await _isolate.dispose();
    await _status.close();
  }
}

/// Chế độ mặc định khi chưa có lựa chọn đã lưu.
AsrExecutionMode defaultAsrExecutionMode({required bool localSupported}) =>
    localSupported ? AsrExecutionMode.local : AsrExecutionMode.server;
