import 'dart:typed_data';

import 'package:muop_agent/features/asr/data/local_asr_isolate_stub.dart'
    if (dart.library.io) 'package:muop_agent/features/asr/data/local_asr_isolate_io.dart'
    as impl;
import 'package:muop_agent/features/asr/domain/asr_entities.dart';

/// Worker nền chạy TinyASR cục bộ qua `dart:ffi`, không chặn luồng giao diện.
/// Native dùng `Isolate` dài hạn (khởi tạo lười), Web dùng bản stub báo không hỗ trợ.
abstract class LocalAsrIsolate {
  factory LocalAsrIsolate() => impl.createLocalAsrIsolate();

  /// `true` nếu thiết bị nạp được thư viện native TinyASR.
  bool get isSupported;

  /// Bản nháp theo thời gian thực của các phiên đang mở.
  Stream<AsrPartialEvent> get partialStream;

  /// Kết quả cuối khi một phiên được [stopSession].
  Stream<AsrFinalEvent> get finalStream;

  /// Mở một phiên nhận dạng (nạp lại model nếu [asrPath] khác lần trước).
  Future<AsrStartResult> startSession({
    required String asrPath,
    required String vadPath,
    required String language,
  });

  /// Đẩy một đoạn PCM16 little-endian mono 16 kHz vào phiên [sessionId].
  void pushPcm16(String sessionId, Uint8List pcm16Bytes);

  /// Chốt phiên, trả văn bản cuối và giải phóng phiên.
  Future<AsrStopResult> stopSession(String sessionId);

  /// Hủy phiên và giải phóng tài nguyên C, không phát kết quả.
  void cancelSession(String sessionId);

  /// Giải phóng model, bộ đệm và dừng Isolate.
  Future<void> dispose();
}
