#ifndef RUNNER_AUDIO_CAPTURE_H_
#define RUNNER_AUDIO_CAPTURE_H_

#include <flutter_linux/flutter_linux.h>

// Đăng ký kênh thu âm micro native cho Linux qua libpulse-simple (tương thích
// cả PipeWire-Pulse và PulseAudio, không phụ thuộc lệnh parecord).
void register_audio_capture_channels(FlView* view);

// Dừng thu âm nếu đang chạy và giải phóng tài nguyên trước khi thoát ứng dụng.
void dispose_audio_capture_channels();

#endif  // RUNNER_AUDIO_CAPTURE_H_
