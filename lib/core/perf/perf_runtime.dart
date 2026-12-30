import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:muop_agent/core/perf/frame_governor.dart';
import 'package:muop_agent/core/storage/local_config_store.dart';

/// Tùy chọn chế độ hiệu năng do người dùng thiết lập.
enum PerfPreference { auto, light }

/// Kiểu callback nhận danh sách [FrameTiming] từ scheduler.
typedef FrameTimingsCallback = void Function(List<FrameTiming> timings);

/// Hàm đăng ký hoặc gỡ [FrameTimingsCallback].
typedef TimingsRegistrar = void Function(FrameTimingsCallback callback);

/// Singleton quản lý mức chất lượng hiệu dụng dựa trên tùy chọn người dùng
/// và bộ điều tiết khung hình [FrameGovernor].
class PerfRuntime {
  PerfRuntime._()
    : _now = DateTime.now,
      _governor = FrameGovernor(),
      _registerTimings = _defaultRegisterTimings,
      _unregisterTimings = _defaultUnregisterTimings {
    _governor.listenable.addListener(_onGovernorChanged);
  }

  /// Thực thể dùng chung toàn ứng dụng.
  static PerfRuntime get instance => _instance;

  static final PerfRuntime _instance = PerfRuntime._();

  static const String _configFileName = 'muop_agent_perf_config.json';
  static const String _preferenceKey = 'preference';
  static const bool _envPerfLog = bool.fromEnvironment('MUOP_PERF_LOG');
  static const Duration _perfLogInterval = Duration(seconds: 5);

  static void _defaultRegisterTimings(FrameTimingsCallback callback) {
    SchedulerBinding.instance.addTimingsCallback(callback);
  }

  static void _defaultUnregisterTimings(FrameTimingsCallback callback) {
    SchedulerBinding.instance.removeTimingsCallback(callback);
  }

  DateTime Function() _now;
  FrameGovernor _governor;
  TimingsRegistrar _registerTimings;
  TimingsRegistrar _unregisterTimings;
  bool? _perfLogEnabledOverride;
  void Function(String message)? _logSink;

  final ValueNotifier<PerfPreference> _preference =
      ValueNotifier<PerfPreference>(PerfPreference.auto);
  final ValueNotifier<PerfTier> _tier = ValueNotifier<PerfTier>(PerfTier.high);
  final ValueNotifier<PerfQuality> _quality = ValueNotifier<PerfQuality>(
    PerfQuality.high,
  );

  int _retainCount = 0;
  int _prefEpoch = 0;
  Future<void> _pendingPersist = Future<void>.value();

  final List<FrameSample> _logBuffer = <FrameSample>[];
  DateTime? _lastLogAt;

  /// Mức chất lượng hiệu dụng: `light` luôn là [PerfTier.low],
  /// `auto` đi theo [FrameGovernor].
  ValueListenable<PerfTier> get tier => _tier;

  /// Tùy chọn chế độ hiệu năng hiện tại.
  ValueListenable<PerfPreference> get preference => _preference;

  /// Bộ thông số chất lượng hiệu dụng hiện tại.
  PerfQuality get quality => _quality.value;

  /// Nguồn lắng nghe thay đổi của [quality].
  ValueListenable<PerfQuality> get qualityListenable => _quality;

  /// Số người giữ đăng ký theo dõi khung hình hiện tại.
  @visibleForTesting
  int get retainCount => _retainCount;

  /// Nạp tùy chọn hiệu năng đã lưu bền; mặc định giữ `auto` nếu thiếu hoặc lỗi.
  Future<void> load() async {
    final epoch = _prefEpoch;
    PerfPreference loaded = PerfPreference.auto;
    try {
      final decoded = await LocalConfigStore.readJson(_configFileName);
      loaded = _parsePreference(decoded[_preferenceKey]);
    } catch (_) {
      loaded = PerfPreference.auto;
    }

    // Không ghi đè nếu người dùng vừa đổi tùy chọn trong lúc đang đọc đĩa.
    if (epoch != _prefEpoch) return;
    _applyPreference(loaded);
  }

  /// Cập nhật tùy chọn hiệu năng và lưu bền qua [LocalConfigStore].
  void setPreference(PerfPreference pref) {
    _prefEpoch++;
    if (_preference.value == pref) return;
    _applyPreference(pref);
    _pendingPersist = _pendingPersist.then((_) => _persist(pref));
  }

  /// Đăng ký sử dụng bộ đo khung hình; callback chỉ gắn khi số người giữ >= 1.
  void retain() {
    _retainCount++;
    if (_retainCount == 1) {
      _lastLogAt = _perfLogEnabled ? _now() : null;
      _logBuffer.clear();
      _registerTimings(_timingsCallback);
    }
  }

  /// Trả lại một lượt giữ; khi về 0 sẽ gỡ callback và đặt lại mức về `high`.
  void release() {
    if (_retainCount == 0) return;
    _retainCount--;
    if (_retainCount == 0) {
      _unregisterTimings(_timingsCallback);
      _logBuffer.clear();
      _lastLogAt = null;
      _governor.reset();
      _syncEffectiveState();
    }
  }

  /// Nạp trực tiếp mẫu khung hình (hữu ích khi kiểm thử không qua [FrameTiming]).
  @visibleForTesting
  void handleFrameSamples(List<FrameSample> samples) {
    if (samples.isEmpty) return;

    if (_preference.value == PerfPreference.auto) {
      _governor.addSamples(samples);
    }

    if (_perfLogEnabled) {
      _recordForPerfLog(samples);
    }
  }

  /// Chờ các lượt ghi cấu hình đang xếp hàng hoàn tất.
  @visibleForTesting
  Future<void> flushPersistForTest() => _pendingPersist;

  /// Đặt lại trạng thái singleton và cho phép tiêm phụ thuộc khi kiểm thử.
  @visibleForTesting
  static void resetForTest({
    FrameGovernor? governor,
    DateTime Function()? now,
    TimingsRegistrar? registerTimings,
    TimingsRegistrar? unregisterTimings,
    bool? perfLogEnabled,
    void Function(String message)? logSink,
  }) {
    _instance._reconfigureForTest(
      governor: governor,
      now: now,
      registerTimings: registerTimings,
      unregisterTimings: unregisterTimings,
      perfLogEnabled: perfLogEnabled,
      logSink: logSink,
    );
  }

  bool get _perfLogEnabled => _perfLogEnabledOverride ?? _envPerfLog;

  void _reconfigureForTest({
    FrameGovernor? governor,
    DateTime Function()? now,
    TimingsRegistrar? registerTimings,
    TimingsRegistrar? unregisterTimings,
    bool? perfLogEnabled,
    void Function(String message)? logSink,
  }) {
    if (_retainCount > 0) {
      _unregisterTimings(_timingsCallback);
    }
    _governor.listenable.removeListener(_onGovernorChanged);

    _retainCount = 0;
    _prefEpoch++;
    _pendingPersist = Future<void>.value();
    _logBuffer.clear();
    _lastLogAt = null;

    _now = now ?? DateTime.now;
    _governor = governor ?? FrameGovernor(now: _now);
    _registerTimings = registerTimings ?? _defaultRegisterTimings;
    _unregisterTimings = unregisterTimings ?? _defaultUnregisterTimings;
    _perfLogEnabledOverride = perfLogEnabled;
    _logSink = logSink;

    _governor.listenable.addListener(_onGovernorChanged);
    _preference.value = PerfPreference.auto;
    _syncEffectiveState();
  }

  /// Giữ một tham chiếu duy nhất để gắn và gỡ đúng cùng một hàm.
  late final FrameTimingsCallback _timingsCallback = _onTimings;

  void _onTimings(List<FrameTiming> timings) {
    if (timings.isEmpty) return;
    final samples = <FrameSample>[
      for (final timing in timings)
        FrameSample(
          buildMicros: timing.buildDuration.inMicroseconds,
          rasterMicros: timing.rasterDuration.inMicroseconds,
          totalSpanMicros: timing.totalSpan.inMicroseconds,
        ),
    ];
    handleFrameSamples(samples);
  }

  void _onGovernorChanged() {
    _syncEffectiveState();
  }

  void _applyPreference(PerfPreference pref) {
    if (_preference.value != pref) {
      _preference.value = pref;
    }
    _syncEffectiveState();
  }

  void _syncEffectiveState() {
    final effectiveTier = _preference.value == PerfPreference.light
        ? PerfTier.low
        : _governor.tier;
    if (_tier.value != effectiveTier) {
      _tier.value = effectiveTier;
    }
    final nextQuality = PerfQuality.forTier(effectiveTier);
    if (_quality.value != nextQuality) {
      _quality.value = nextQuality;
    }
  }

  Future<void> _persist(PerfPreference pref) async {
    try {
      await LocalConfigStore.writeJson(_configFileName, <String, dynamic>{
        _preferenceKey: pref == PerfPreference.light ? 'light' : 'auto',
      });
    } catch (_) {}
  }

  static PerfPreference _parsePreference(Object? raw) {
    if (raw == 'light') return PerfPreference.light;
    return PerfPreference.auto;
  }

  void _recordForPerfLog(List<FrameSample> samples) {
    final now = _now();
    _logBuffer.addAll(samples);
    final last = _lastLogAt;
    if (last == null) {
      _lastLogAt = now;
      return;
    }
    if (now.difference(last) < _perfLogInterval) return;

    final count = _logBuffer.length;
    if (count == 0) {
      _lastLogAt = now;
      return;
    }

    final builds = <int>[for (final s in _logBuffer) s.buildMicros]..sort();
    final rasters = <int>[for (final s in _logBuffer) s.rasterMicros]..sort();
    final budgetMicros = _governor.budget.inMicroseconds;
    var overdue = 0;
    for (final sample in _logBuffer) {
      if (sample.worstMicros > budgetMicros) overdue++;
    }

    final line =
        '[muop-perf] tier=${_tier.value.name} frames=$count '
        'build=p50:${_ms(_percentile(builds, 50))}ms/p90:${_ms(_percentile(builds, 90))}ms '
        'raster=p50:${_ms(_percentile(rasters, 50))}ms/p90:${_ms(_percentile(rasters, 90))}ms '
        'overdue=${(overdue * 100 / count).toStringAsFixed(1)}%';

    (_logSink ?? debugPrint)(line);
    _logBuffer.clear();
    _lastLogAt = now;
  }

  static int _percentile(List<int> sorted, int percentile) {
    if (sorted.isEmpty) return 0;
    final index = ((percentile * (sorted.length - 1)) / 100).round();
    return sorted[index.clamp(0, sorted.length - 1)];
  }

  static String _ms(int micros) => (micros / 1000.0).toStringAsFixed(1);
}
