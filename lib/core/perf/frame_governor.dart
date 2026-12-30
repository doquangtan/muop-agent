import 'dart:collection';

import 'package:flutter/foundation.dart';

/// Các mức chất lượng kết xuất của chế độ Văn phòng.
enum PerfTier { high, medium, low }

/// Tập thông số chất lượng ứng với một [PerfTier].
@immutable
class PerfQuality {
  const PerfQuality({
    required this.spriteFps,
    required this.walkFps,
    required this.decorativeAnimations,
    required this.showActorTags,
    required this.maxBakeLevel,
  });

  /// Tốc độ khung hình hoạt ảnh sprite đứng yên / làm việc.
  final int spriteFps;

  /// Tốc độ khung hình hoạt ảnh đi bộ.
  final int walkFps;

  /// Cho phép các hoạt ảnh trang trí không thiết yếu.
  final bool decorativeAnimations;

  /// Hiện nhãn tên / trạng thái trên nhân vật.
  final bool showActorTags;

  /// Mức nướng bitmap nền tối đa: `0 = low`, `1 = mid`, `2 = high`.
  final int maxBakeLevel;

  static const PerfQuality high = PerfQuality(
    spriteFps: 12,
    walkFps: 24,
    decorativeAnimations: true,
    showActorTags: true,
    maxBakeLevel: 2,
  );

  static const PerfQuality medium = PerfQuality(
    spriteFps: 8,
    walkFps: 12,
    decorativeAnimations: false,
    showActorTags: true,
    maxBakeLevel: 1,
  );

  static const PerfQuality low = PerfQuality(
    spriteFps: 4,
    walkFps: 8,
    decorativeAnimations: false,
    showActorTags: false,
    maxBakeLevel: 1,
  );

  /// Trả về thông số chất lượng tương ứng với [tier].
  static PerfQuality forTier(PerfTier tier) {
    switch (tier) {
      case PerfTier.high:
        return high;
      case PerfTier.medium:
        return medium;
      case PerfTier.low:
        return low;
    }
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is PerfQuality &&
        other.spriteFps == spriteFps &&
        other.walkFps == walkFps &&
        other.decorativeAnimations == decorativeAnimations &&
        other.showActorTags == showActorTags &&
        other.maxBakeLevel == maxBakeLevel;
  }

  @override
  int get hashCode => Object.hash(
    spriteFps,
    walkFps,
    decorativeAnimations,
    showActorTags,
    maxBakeLevel,
  );

  @override
  String toString() =>
      'PerfQuality(spriteFps: $spriteFps, walkFps: $walkFps, '
      'decorativeAnimations: $decorativeAnimations, '
      'showActorTags: $showActorTags, maxBakeLevel: $maxBakeLevel)';
}

/// Một mẫu thời gian kết xuất của một khung hình (đơn vị micro giây).
@immutable
class FrameSample {
  const FrameSample({
    required this.buildMicros,
    required this.rasterMicros,
    required this.totalSpanMicros,
  });

  final int buildMicros;
  final int rasterMicros;
  final int totalSpanMicros;

  /// Thời gian lớn hơn giữa pha build và pha raster.
  int get worstMicros =>
      buildMicros >= rasterMicros ? buildMicros : rasterMicros;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is FrameSample &&
        other.buildMicros == buildMicros &&
        other.rasterMicros == rasterMicros &&
        other.totalSpanMicros == totalSpanMicros;
  }

  @override
  int get hashCode => Object.hash(buildMicros, rasterMicros, totalSpanMicros);

  @override
  String toString() =>
      'FrameSample(buildMicros: $buildMicros, rasterMicros: $rasterMicros, '
      'totalSpanMicros: $totalSpanMicros)';
}

/// Bộ điều tiết chất lượng xác định dựa trên cửa sổ trượt của thời gian khung hình.
class FrameGovernor {
  FrameGovernor({
    Duration budget = defaultBudget,
    this.window = 90,
    this.ceiling = PerfTier.high,
    DateTime Function()? now,
  }) : assert(budget > Duration.zero, 'budget must be positive'),
       assert(window > 0, 'window must be positive'),
       _budgetMicros = budget.inMicroseconds,
       _now = now ?? DateTime.now,
       _tier = ValueNotifier<PerfTier>(ceiling);

  /// Ngân sách mặc định ứng với ~60 Hz (16.7 ms).
  static const Duration defaultBudget = Duration(microseconds: 16700);

  /// Số mẫu tối thiểu trong cửa sổ để xét hạ mức.
  static const int minDowngradeSamples = 45;

  /// Số mẫu tối thiểu trong cửa sổ để xét nâng mức.
  static const int minUpgradeSamples = 90;

  /// Ngưỡng tỷ lệ khung quá hạn (%) để hạ mức.
  static const int downgradeOverduePercent = 25;

  /// Ngưỡng tỷ lệ khung quá hạn (%) để nâng mức.
  static const int upgradeOverduePercent = 3;

  /// Thời gian chờ sau khi đổi mức trước khi cho phép đổi tiếp (chống nhấp nháy).
  static const Duration cooldownDuration = Duration(seconds: 6);

  /// Thời gian tối thiểu kể từ lần đổi trước để cho phép nâng mức.
  static const Duration upgradeMinInterval = Duration(seconds: 10);

  /// Kích thước cửa sổ trượt.
  final int window;

  /// Mức chất lượng tối đa được phép nâng lên.
  final PerfTier ceiling;

  final DateTime Function() _now;
  final ValueNotifier<PerfTier> _tier;
  final ListQueue<FrameSample> _samples = ListQueue<FrameSample>();

  int _budgetMicros;
  DateTime? _lastChangeAt;

  /// Ngân sách thời gian cho một khung hình.
  Duration get budget => Duration(microseconds: _budgetMicros);

  /// Cập nhật ngân sách khung hình theo tần số quét màn hình mới.
  void setBudget(Duration budget) {
    assert(budget > Duration.zero, 'budget must be positive');
    _budgetMicros = budget.inMicroseconds;
  }

  /// Mức chất lượng hiện tại.
  PerfTier get tier => _tier.value;

  /// Nguồn lắng nghe thay đổi của [tier].
  ValueListenable<PerfTier> get listenable => _tier;

  /// Nạp thêm một lô mẫu khung hình và đánh giá lại mức chất lượng.
  void addSamples(List<FrameSample> samples) {
    if (samples.isEmpty) return;

    for (final sample in samples) {
      _samples.addLast(sample);
      if (_samples.length > window) {
        _samples.removeFirst();
      }
    }

    _evaluate();
  }

  /// Xóa lịch sử mẫu và đưa mức chất lượng về [ceiling].
  void reset() {
    _samples.clear();
    _lastChangeAt = null;
    if (_tier.value != ceiling) {
      _tier.value = ceiling;
    }
  }

  /// Giải phóng tài nguyên thông báo nội bộ.
  void dispose() {
    _tier.dispose();
  }

  void _evaluate() {
    final count = _samples.length;
    if (count < minDowngradeSamples) return;

    final now = _now();
    final lastChange = _lastChangeAt;
    if (lastChange != null && now.difference(lastChange) < cooldownDuration) {
      return;
    }

    var overdue = 0;
    for (final sample in _samples) {
      if (sample.worstMicros > _budgetMicros) {
        overdue++;
      }
    }

    final current = _tier.value;

    // Hạ một bậc khi đủ mẫu và >= 25% khung quá hạn.
    if (overdue * 100 >= count * downgradeOverduePercent &&
        current.index < PerfTier.low.index) {
      _changeTier(PerfTier.values[current.index + 1], now);
      return;
    }

    // Nâng một bậc khi đủ 90 mẫu, <= 3% quá hạn, qua cooldown và >= 10 giây.
    final enoughElapsed =
        lastChange == null || now.difference(lastChange) >= upgradeMinInterval;
    if (count >= minUpgradeSamples &&
        overdue * 100 <= count * upgradeOverduePercent &&
        enoughElapsed &&
        current.index > ceiling.index) {
      _changeTier(PerfTier.values[current.index - 1], now);
    }
  }

  void _changeTier(PerfTier next, DateTime at) {
    _samples.clear();
    _lastChangeAt = at;
    _tier.value = next;
  }
}
