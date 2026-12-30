import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'package:muop_agent/features/asr/data/local_asr_isolate.dart';
import 'package:muop_agent/features/asr/data/tinyasr_ffi_bindings.dart'
    show TinyAsrTranscriptAccumulator, kTinyAsrMinVersion;
import 'package:muop_agent/features/asr/data/tinyasr_ffi_bindings_io.dart';
import 'package:muop_agent/features/asr/domain/asr_entities.dart';
import 'package:muop_agent/features/asr/domain/asr_execution_mode.dart';

LocalAsrIsolate createLocalAsrIsolate() => LocalAsrIsolateIo();

const int _errBufferLen = 512;

// ---------------------------------------------------------------------------
// Phía luồng chính
// ---------------------------------------------------------------------------

/// Điều khiển một `Isolate` dài hạn giữ model/phiên TinyASR (khởi tạo lười).
class LocalAsrIsolateIo implements LocalAsrIsolate {
  LocalAsrIsolateIo();

  final StreamController<AsrPartialEvent> _partials =
      StreamController<AsrPartialEvent>.broadcast();
  final StreamController<AsrFinalEvent> _finals =
      StreamController<AsrFinalEvent>.broadcast();
  final Map<int, Completer<Map<Object?, Object?>>> _pending =
      <int, Completer<Map<Object?, Object?>>>{};

  Future<SendPort>? _starting;
  SendPort? _port;
  ReceivePort? _inbox;
  ReceivePort? _exitPort;
  int _nextRequestId = 1;
  bool _disposed = false;

  @override
  bool get isSupported => isTinyAsrNativeAvailable();

  @override
  Stream<AsrPartialEvent> get partialStream => _partials.stream;

  @override
  Stream<AsrFinalEvent> get finalStream => _finals.stream;

  Future<SendPort> _ensureStarted() => _starting ??= _spawn();

  Future<SendPort> _spawn() async {
    final inbox = ReceivePort();
    final exitPort = ReceivePort();
    final ready = Completer<SendPort>();
    _inbox = inbox;
    _exitPort = exitPort;
    inbox.listen((Object? message) {
      if (message is SendPort) {
        if (!ready.isCompleted) ready.complete(message);
      } else if (message is Map) {
        _onWorkerMessage(message);
      }
    });
    exitPort.listen((_) => _onWorkerExit());
    try {
      await Isolate.spawn<SendPort>(
        _workerMain,
        inbox.sendPort,
        onExit: exitPort.sendPort,
        debugName: 'local-asr',
      );
    } catch (_) {
      _teardown();
      rethrow;
    }
    final port = await ready.future;
    _port = port;
    return port;
  }

  void _onWorkerMessage(Map<Object?, Object?> message) {
    switch (message['kind']) {
      case 'reply':
        final id = message['id'];
        final completer = id is int ? _pending.remove(id) : null;
        if (completer != null && !completer.isCompleted) {
          completer.complete(message);
        }
      case 'partial':
        if (!_partials.isClosed) {
          _partials.add(
            AsrPartialEvent(
              sessionId: message['sessionId'] as String,
              committed: message['committed'] as String,
              partial: message['partial'] as String,
              text: message['text'] as String,
            ),
          );
        }
      case 'final':
        if (!_finals.isClosed) {
          _finals.add(
            AsrFinalEvent(
              sessionId: message['sessionId'] as String,
              text: message['text'] as String,
            ),
          );
        }
    }
  }

  void _onWorkerExit() {
    final stranded = List<Completer<Map<Object?, Object?>>>.of(
      _pending.values,
    );
    _pending.clear();
    for (final completer in stranded) {
      if (!completer.isCompleted) {
        completer.complete(<Object?, Object?>{
          'ok': false,
          'errorCode': 'isolate_error',
          'error': 'Tiến trình nhận dạng giọng nói cục bộ đã dừng đột ngột.',
        });
      }
    }
    _teardown();
  }

  void _teardown() {
    _inbox?.close();
    _exitPort?.close();
    _inbox = null;
    _exitPort = null;
    _starting = null;
    _port = null;
  }

  Future<Map<Object?, Object?>> _request(
    Map<String, Object?> command,
  ) async {
    final SendPort port;
    try {
      port = await _ensureStarted();
    } catch (e) {
      return <Object?, Object?>{
        'ok': false,
        'errorCode': 'isolate_error',
        'error': 'Không khởi tạo được luồng nhận dạng giọng nói: $e',
      };
    }
    final id = _nextRequestId++;
    final completer = Completer<Map<Object?, Object?>>();
    _pending[id] = completer;
    port.send(<String, Object?>{...command, 'id': id});
    return completer.future;
  }

  @override
  Future<AsrStartResult> startSession({
    required String asrPath,
    required String vadPath,
    required String language,
  }) async {
    if (_disposed) {
      return const AsrStartResult(
        ok: false,
        errorCode: 'isolate_error',
        error: 'Bộ nhận dạng cục bộ đã đóng.',
      );
    }
    if (!isTinyAsrNativeAvailable()) {
      return const AsrStartResult(
        ok: false,
        errorCode: 'native_unavailable',
        error: 'Thiết bị thiếu thư viện TinyASR cục bộ (libtinyasr_ffi).',
      );
    }
    final reply = await _request(<String, Object?>{
      'op': 'start',
      'asrPath': asrPath,
      'vadPath': vadPath,
      'language': language,
    });
    return AsrStartResult(
      ok: reply['ok'] == true,
      sessionId: (reply['sessionId'] as String?) ?? '',
      language: (reply['language'] as String?) ?? language,
      sampleRate: (reply['sampleRate'] as int?) ?? kLocalAsrSampleRate,
      errorCode: (reply['errorCode'] as String?) ?? '',
      error: (reply['error'] as String?) ?? '',
    );
  }

  @override
  void pushPcm16(String sessionId, Uint8List pcm16Bytes) {
    final port = _port;
    if (port == null || sessionId.isEmpty || pcm16Bytes.isEmpty) return;
    port.send(<String, Object?>{
      'op': 'push',
      'sessionId': sessionId,
      'pcm': TransferableTypedData.fromList(<TypedData>[pcm16Bytes]),
    });
  }

  @override
  Future<AsrStopResult> stopSession(String sessionId) async {
    if (sessionId.isEmpty) return const AsrStopResult(ok: true);
    if (_starting == null) {
      return const AsrStopResult(
        ok: false,
        error: 'Phiên nhận dạng cục bộ không còn tồn tại.',
      );
    }
    final reply = await _request(<String, Object?>{
      'op': 'stop',
      'sessionId': sessionId,
    });
    return AsrStopResult(
      ok: reply['ok'] == true,
      sessionId: sessionId,
      text: (reply['text'] as String?) ?? '',
      error: (reply['error'] as String?) ?? '',
    );
  }

  @override
  void cancelSession(String sessionId) {
    final starting = _starting;
    if (starting == null || sessionId.isEmpty) return;
    // Lệnh gửi sau mọi `push` đã xếp hàng nên giữ đúng thứ tự.
    unawaited(
      starting.then(
        (port) => port.send(<String, Object?>{
          'op': 'cancel',
          'sessionId': sessionId,
        }),
        onError: (_) {},
      ),
    );
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    if (_starting != null) {
      await _request(<String, Object?>{'op': 'shutdown'});
      _teardown();
    }
    await _partials.close();
    await _finals.close();
  }
}

// ---------------------------------------------------------------------------
// Phía Isolate nền (mọi lời gọi C chạy ở đây)
// ---------------------------------------------------------------------------

void _workerMain(SendPort toMain) {
  final commands = ReceivePort();
  toMain.send(commands.sendPort);
  final worker = _AsrWorker(toMain);
  commands.listen((Object? message) {
    if (message is! Map) return;
    final id = message['id'];
    switch (message['op']) {
      case 'start':
        _reply(
          toMain,
          id,
          worker.start(
            message['asrPath'] as String,
            message['vadPath'] as String,
            message['language'] as String,
          ),
        );
      case 'push':
        worker.push(
          message['sessionId'] as String,
          (message['pcm'] as TransferableTypedData).materialize().asUint8List(),
        );
      case 'stop':
        _reply(toMain, id, worker.stop(message['sessionId'] as String));
      case 'cancel':
        worker.cancel(message['sessionId'] as String);
      case 'shutdown':
        worker.dispose();
        _reply(toMain, id, <String, Object?>{'ok': true});
        commands.close();
    }
  });
}

void _reply(SendPort toMain, Object? id, Map<String, Object?> payload) {
  toMain.send(<String, Object?>{...payload, 'kind': 'reply', 'id': id});
}

class _WorkerSession {
  _WorkerSession(this.id, this.pointer, this.language);

  final String id;
  final Pointer<Void> pointer;
  final String language;
  final TinyAsrTranscriptAccumulator accumulator =
      TinyAsrTranscriptAccumulator();
  String lastEmitted = '';

  /// Byte lẻ còn dư của khối PCM16 trước (khi khối bị cắt giữa một mẫu).
  int? carryByte;
}

class _AsrWorker {
  _AsrWorker(this._toMain);

  final SendPort _toMain;
  final Map<String, _WorkerSession> _sessions = <String, _WorkerSession>{};

  TinyAsrFfiBindings? _bindings;
  Pointer<Void> _models = nullptr;
  String _loadedAsrPath = '';
  String _loadedVadPath = '';

  Pointer<Float> _pcmBuffer = nullptr;
  int _pcmCapacity = 0;
  int _nextSessionNumber = 1;

  Map<String, Object?> _fail(String code, String error) => <String, Object?>{
    'ok': false,
    'errorCode': code,
    'error': error,
  };

  Map<String, Object?> start(String asrPath, String vadPath, String language) {
    final TinyAsrFfiBindings bindings;
    try {
      bindings = _bindings ??= TinyAsrFfiBindings.open();
    } catch (e) {
      return _fail('native_unavailable', 'Không nạp được TinyASR native: $e');
    }
    if (bindings.version() < kTinyAsrMinVersion) {
      return _fail(
        'native_unavailable',
        'Thư viện TinyASR quá cũ (cần phiên bản >= $kTinyAsrMinVersion).',
      );
    }

    final loadError = _ensureModels(bindings, asrPath, vadPath);
    if (loadError != null) return loadError;

    final err = calloc<Uint8>(_errBufferLen);
    final lang = language.toNativeUtf8();
    try {
      final session = bindings.sessionNew(
        _models,
        lang,
        nullptr,
        4,
        0,
        err,
        _errBufferLen,
      );
      if (session == nullptr) {
        return _fail(
          'session_failed',
          readTinyAsrError(
            err,
            _errBufferLen,
            'Không mở được phiên TinyASR cho ngôn ngữ "$language".',
          ),
        );
      }
      final id = 'local-${_nextSessionNumber++}';
      _sessions[id] = _WorkerSession(id, session, language);
      return <String, Object?>{
        'ok': true,
        'sessionId': id,
        'language': language,
        'sampleRate': kLocalAsrSampleRate,
      };
    } catch (e) {
      return _fail('session_failed', 'Lỗi mở phiên TinyASR: $e');
    } finally {
      calloc.free(lang);
      calloc.free(err);
    }
  }

  /// Nạp (hoặc dùng lại) model; trả `null` nếu thành công, ngược lại là lỗi.
  Map<String, Object?>? _ensureModels(
    TinyAsrFfiBindings bindings,
    String asrPath,
    String vadPath,
  ) {
    if (_models != nullptr &&
        _loadedAsrPath == asrPath &&
        _loadedVadPath == vadPath) {
      return null;
    }
    _freeModels(); // Đổi gói `.tzf`: giải phóng phiên và model cũ trước.

    final err = calloc<Uint8>(_errBufferLen);
    final asr = asrPath.toNativeUtf8();
    final vad = vadPath.toNativeUtf8();
    try {
      final models = bindings.loadFile(asr, vad, err, _errBufferLen);
      if (models == nullptr) {
        return _fail(
          'model_load_failed',
          readTinyAsrError(
            err,
            _errBufferLen,
            'Không nạp được mô hình TinyASR từ thiết bị.',
          ),
        );
      }
      final threads = (Platform.numberOfProcessors ~/ 2).clamp(2, 4);
      bindings.setThreads(models, threads);
      _models = models;
      _loadedAsrPath = asrPath;
      _loadedVadPath = vadPath;
      return null;
    } catch (e) {
      return _fail('model_load_failed', 'Lỗi nạp mô hình TinyASR: $e');
    } finally {
      calloc.free(asr);
      calloc.free(vad);
      calloc.free(err);
    }
  }

  void _freeModels() {
    final bindings = _bindings;
    for (final session in _sessions.values) {
      bindings?.sessionFree(session.pointer);
    }
    _sessions.clear();
    if (_models != nullptr) {
      bindings?.free(_models);
    }
    _models = nullptr;
    _loadedAsrPath = '';
    _loadedVadPath = '';
  }

  void push(String sessionId, Uint8List bytes) {
    final session = _sessions[sessionId];
    final bindings = _bindings;
    if (session == null || bindings == null) return;

    var data = bytes;
    final carry = session.carryByte;
    if (carry != null) {
      data = Uint8List(bytes.length + 1)
        ..[0] = carry
        ..setRange(1, bytes.length + 1, bytes);
      session.carryByte = null;
    }
    final samples = data.length ~/ 2;
    if (data.length.isOdd) session.carryByte = data[data.length - 1];
    if (samples == 0) return;

    _ensurePcmCapacity(samples);
    final view = ByteData.sublistView(data);
    final out = _pcmBuffer.asTypedList(samples);
    for (var i = 0; i < samples; i++) {
      out[i] = view.getInt16(i * 2, Endian.little) / 32768.0;
    }

    try {
      final raw = bindings.sessionPush(session.pointer, _pcmBuffer, samples);
      final json = raw == nullptr ? null : raw.toDartString();
      if (session.accumulator.applyJson(json)) _emitPartial(session);
    } catch (_) {
      // Một đoạn lỗi không được làm sập phiên; đoạn sau vẫn tiếp tục.
    }
  }

  void _emitPartial(_WorkerSession session) {
    final transcript = session.accumulator.transcript;
    if (transcript.combined == session.lastEmitted) return;
    session.lastEmitted = transcript.combined;
    _toMain.send(<String, Object?>{
      'kind': 'partial',
      'sessionId': session.id,
      'committed': transcript.committed,
      'partial': transcript.partial,
      'text': transcript.combined,
    });
  }

  Map<String, Object?> stop(String sessionId) {
    final session = _sessions.remove(sessionId);
    final bindings = _bindings;
    if (session == null || bindings == null) {
      return _fail('session_missing', 'Phiên nhận dạng cục bộ không còn tồn tại.');
    }
    try {
      final raw = bindings.sessionFinish(session.pointer);
      final json = raw == nullptr ? null : raw.toDartString();
      session.accumulator.applyJson(json);
      final text = session.accumulator.combined;
      _toMain.send(<String, Object?>{
        'kind': 'final',
        'sessionId': sessionId,
        'text': text,
      });
      return <String, Object?>{'ok': true, 'text': text};
    } catch (e) {
      return _fail('session_failed', 'Lỗi chốt phiên nhận dạng: $e');
    } finally {
      bindings.sessionFree(session.pointer);
    }
  }

  void cancel(String sessionId) {
    final session = _sessions.remove(sessionId);
    if (session != null) _bindings?.sessionFree(session.pointer);
  }

  void _ensurePcmCapacity(int samples) {
    if (samples <= _pcmCapacity) return;
    if (_pcmBuffer != nullptr) calloc.free(_pcmBuffer);
    _pcmCapacity = samples < 4096 ? 4096 : samples;
    _pcmBuffer = calloc<Float>(_pcmCapacity);
  }

  void dispose() {
    _freeModels();
    if (_pcmBuffer != nullptr) calloc.free(_pcmBuffer);
    _pcmBuffer = nullptr;
    _pcmCapacity = 0;
  }
}
