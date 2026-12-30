import 'dart:typed_data';

import 'package:muop_agent/features/asr/data/local_asr_isolate.dart';
import 'package:muop_agent/features/asr/domain/asr_entities.dart';

/// Factory bản stub cho Web (không có `dart:ffi`/`dart:isolate` native).
LocalAsrIsolate createLocalAsrIsolate() => const LocalAsrIsolateStub();

/// Bản stub: TinyASR cục bộ không hỗ trợ trên Web, luôn báo lỗi rõ ràng.
class LocalAsrIsolateStub implements LocalAsrIsolate {
  const LocalAsrIsolateStub();

  static const String _message =
      'TinyASR cục bộ không hỗ trợ trên nền tảng Web.';

  @override
  bool get isSupported => false;

  @override
  Stream<AsrPartialEvent> get partialStream => const Stream.empty();

  @override
  Stream<AsrFinalEvent> get finalStream => const Stream.empty();

  @override
  Future<AsrStartResult> startSession({
    required String asrPath,
    required String vadPath,
    required String language,
  }) async => const AsrStartResult(
    ok: false,
    errorCode: 'native_unavailable',
    error: _message,
  );

  @override
  void pushPcm16(String sessionId, Uint8List pcm16Bytes) {}

  @override
  Future<AsrStopResult> stopSession(String sessionId) async =>
      const AsrStopResult(ok: false, error: _message);

  @override
  void cancelSession(String sessionId) {}

  @override
  Future<void> dispose() async {}
}
