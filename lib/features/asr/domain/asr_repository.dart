import 'dart:typed_data';

import 'package:muop_agent/features/asr/domain/asr_entities.dart';

/// Giao diện kết nối TinyASR giữa giao diện Flutter và Rust Server.
abstract class AsrRepository {
  Stream<AsrStatus> get statusStream;
  Stream<AsrPartialEvent> get partialStream;
  Stream<AsrFinalEvent> get finalStream;

  Future<AsrStatus?> fetchStatus(String serverAddress);

  Future<({bool ok, String error, AsrStatus? status})> downloadModel(
    String serverAddress, {
    String? language,
  });

  Future<({bool ok, String error, AsrStatus? status})> setLanguage(
    String serverAddress,
    String language,
  );

  Future<AsrStartResult> startSession({String? language});

  void sendAudioChunk(String sessionId, Uint8List pcm16Bytes);

  Future<AsrStopResult> stopSession(String sessionId);

  void cancelSession(String sessionId);
}
