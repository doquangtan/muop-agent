import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/services.dart';
import 'package:record/record.dart';

import 'package:muop_agent/features/asr/domain/voice_recorder.dart';

/// Bộ thu âm đa nền tảng:
/// - Trên Linux Desktop: dùng kênh native `libpulse-simple` (`linux/runner/audio_capture.cc`)
///   để hoạt động mượt trên cả PipeWire và PulseAudio mà không cần cài thêm `parecord`.
/// - Trên Android, iOS, macOS, Web: dùng `package:record` trả về luồng PCM16 16 kHz mono.
class PlatformVoiceAudioRecorder implements VoiceAudioRecorder {
  static const MethodChannel _linuxMethod = MethodChannel(
    'vn.muop.agents/audio_capture',
  );
  static const EventChannel _linuxEvents = EventChannel(
    'vn.muop.agents/audio_capture/stream',
  );

  bool get _useLinuxNative =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.linux;

  AudioRecorder? _pluginRecorder;
  StreamController<Uint8List>? _linuxController;
  StreamSubscription<dynamic>? _linuxEventSub;

  @override
  Future<Stream<Uint8List>> start({
    int sampleRate = 16000,
    int channels = 1,
  }) async {
    if (_useLinuxNative) {
      return _startLinuxNative(sampleRate: sampleRate, channels: channels);
    }
    return _startRecordPlugin(sampleRate: sampleRate, channels: channels);
  }

  Future<Stream<Uint8List>> _startLinuxNative({
    required int sampleRate,
    required int channels,
  }) async {
    await stop();
    final ctrl = StreamController<Uint8List>();
    _linuxController = ctrl;
    _linuxEventSub = _linuxEvents.receiveBroadcastStream().listen(
      (dynamic event) {
        if (ctrl.isClosed) return;
        if (event is Uint8List) {
          ctrl.add(event);
        } else if (event is List<int>) {
          ctrl.add(Uint8List.fromList(event));
        }
      },
      onError: (Object error, StackTrace st) {
        if (!ctrl.isClosed) {
          ctrl.addError(error, st);
        }
      },
    );

    final dynamic raw = await _linuxMethod.invokeMethod<dynamic>('start', {
      'sampleRate': sampleRate,
      'channels': channels,
    });
    final ok = raw is Map && raw['ok'] == true;
    if (!ok) {
      final err = (raw is Map && raw['error'] is String)
          ? raw['error'] as String
          : 'Không mở được micro trên máy Linux.';
      await stop();
      throw Exception(err);
    }
    return ctrl.stream;
  }

  Future<Stream<Uint8List>> _startRecordPlugin({
    required int sampleRate,
    required int channels,
  }) async {
    await stop();
    final recorder = _pluginRecorder ??= AudioRecorder();
    final allowed = await recorder.hasPermission();
    if (!allowed) {
      throw Exception(
        'Ứng dụng chưa được cấp quyền sử dụng micro. Hãy cấp quyền trong Cài đặt thiết bị.',
      );
    }
    return recorder.startStream(
      RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: sampleRate,
        numChannels: channels,
      ),
    );
  }

  @override
  Future<void> stop() async {
    if (_useLinuxNative) {
      try {
        await _linuxMethod.invokeMethod<void>('stop');
      } catch (_) {}
      final sub = _linuxEventSub;
      _linuxEventSub = null;
      if (sub != null) {
        unawaited(sub.cancel().catchError((_) {}));
      }
      final ctrl = _linuxController;
      _linuxController = null;
      if (ctrl != null && !ctrl.isClosed) {
        unawaited(ctrl.close());
      }
      return;
    }
    final recorder = _pluginRecorder;
    if (recorder != null) {
      try {
        if (await recorder.isRecording()) {
          await recorder.stop();
        }
      } catch (_) {}
    }
  }

  @override
  Future<void> dispose() async {
    await stop();
    final recorder = _pluginRecorder;
    _pluginRecorder = null;
    if (recorder != null) {
      try {
        await recorder.dispose();
      } catch (_) {}
    }
  }
}
