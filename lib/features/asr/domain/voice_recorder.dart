import 'dart:math' as math;
import 'dart:typed_data';

/// Nguồn thu âm micro trả về luồng PCM 16-bit little-endian mono (mặc định 16 kHz).
abstract class VoiceAudioRecorder {
  Future<Stream<Uint8List>> start({int sampleRate = 16000, int channels = 1});
  Future<void> stop();
  Future<void> dispose();
}

/// Tính mức âm lượng chuẩn hóa `[0.0, 1.0]` từ một khung PCM16 little-endian để hiển thị vạch sóng micro.
double computePcm16Level(Uint8List bytes) {
  final sampleCount = bytes.length ~/ 2;
  if (sampleCount == 0) return 0.0;
  final data = ByteData.sublistView(bytes);
  var sumSquares = 0.0;
  for (var i = 0; i < sampleCount; i++) {
    final s = data.getInt16(i * 2, Endian.little) / 32768.0;
    sumSquares += s * s;
  }
  final rms = math.sqrt(sumSquares / sampleCount);
  // Tăng độ nhạy cho giọng nói bình thường (RMS ~0.02..0.25) mà vẫn kẹp gọn trong 0..1.
  return (rms * 5.2).clamp(0.0, 1.0);
}
