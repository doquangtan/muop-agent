import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:muop_agent/core/state/split_tools_provider.dart';
import 'package:muop_agent/core/storage/local_config_store.dart';

/// Tỉ lệ chiều rộng vùng trái khi chia đôi màn hình, lưu riêng theo từng id công cụ.
/// Explore mặc định 0.70 (chat ~30% bên phải), các công cụ khác mặc định 0.50.
@immutable
class SplitLayoutConfig {
  const SplitLayoutConfig({this.fractions = const {}});

  static const double exploreDefaultFraction = 0.70;
  static const double defaultFraction = 0.50;
  static const double minStoredFraction = 0.10;
  static const double maxStoredFraction = 0.90;

  static const SplitLayoutConfig defaults = SplitLayoutConfig();

  final Map<String, double> fractions;

  /// Tỉ lệ mặc định theo id công cụ (dùng khi chưa có giá trị lưu hoặc khi nhấp đúp).
  static double defaultFractionFor(String toolId) {
    if (toolId == SplitToolKind.explore.id) return exploreDefaultFraction;
    return defaultFraction;
  }

  /// Tỉ lệ mặc định theo [SplitToolKind].
  static double defaultFractionForKind(SplitToolKind kind) =>
      defaultFractionFor(kind.id);

  /// Đưa tỉ lệ về khoảng hợp lệ để lưu cấu hình.
  static double clampFraction(double value) {
    if (!value.isFinite) return defaultFraction;
    return value.clamp(minStoredFraction, maxStoredFraction).toDouble();
  }

  /// Lấy tỉ lệ đã lưu của [toolId], hoặc mặc định nếu chưa tuỳ chỉnh.
  double fractionFor(String toolId) {
    final saved = fractions[toolId];
    if (saved == null) return defaultFractionFor(toolId);
    return clampFraction(saved);
  }

  /// Lấy tỉ lệ đã lưu theo [SplitToolKind].
  double fractionForKind(SplitToolKind kind) => fractionFor(kind.id);

  SplitLayoutConfig withFraction(String toolId, double fraction) {
    final clamped = clampFraction(fraction);
    final next = Map<String, double>.of(fractions);
    next[toolId] = clamped;
    return SplitLayoutConfig(fractions: Map<String, double>.unmodifiable(next));
  }

  SplitLayoutConfig withoutTool(String toolId) {
    if (!fractions.containsKey(toolId)) return this;
    final next = Map<String, double>.of(fractions)..remove(toolId);
    return SplitLayoutConfig(fractions: Map<String, double>.unmodifiable(next));
  }

  Map<String, dynamic> toJson() => {
    for (final entry in fractions.entries) entry.key: entry.value,
  };

  factory SplitLayoutConfig.fromJson(Map<String, dynamic> json) {
    final map = <String, double>{};
    for (final entry in json.entries) {
      final raw = entry.value;
      if (raw is num && raw.isFinite) {
        map[entry.key] = clampFraction(raw.toDouble());
      }
    }
    return SplitLayoutConfig(fractions: Map<String, double>.unmodifiable(map));
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SplitLayoutConfig && mapEquals(fractions, other.fractions);

  @override
  int get hashCode => Object.hashAllUnordered(
    fractions.entries.map((e) => Object.hash(e.key, e.value)),
  );
}

/// Quản lý và lưu bền vững tỉ lệ chia đôi theo từng công cụ.
final splitLayoutProvider =
    NotifierProvider<SplitLayoutNotifier, SplitLayoutConfig>(
      SplitLayoutNotifier.new,
    );

class SplitLayoutNotifier extends Notifier<SplitLayoutConfig> {
  static const String _fileName = 'muop_agent_split_layout_config.json';

  bool _disposed = false;
  bool _hydrated = false;
  final Set<String> _dirtyToolIds = {};

  @override
  SplitLayoutConfig build() {
    _disposed = false;
    _hydrated = false;
    _dirtyToolIds.clear();
    ref.onDispose(() => _disposed = true);
    unawaited(_loadInitialFromStore());
    return SplitLayoutConfig.defaults;
  }

  /// Nạp cấu hình tỉ lệ chia đôi đã lưu từ [LocalConfigStore].
  static Future<SplitLayoutConfig> loadSavedConfig() async {
    final decoded = await LocalConfigStore.readJson(_fileName);
    if (decoded.isEmpty) return SplitLayoutConfig.defaults;
    return SplitLayoutConfig.fromJson(decoded);
  }

  Future<void> _loadInitialFromStore() async {
    final saved = await loadSavedConfig();
    if (_disposed || _hydrated) return;
    _hydrated = true;
    if (saved.fractions.isEmpty) return;
    final merged = Map<String, double>.of(state.fractions);
    for (final entry in saved.fractions.entries) {
      if (!_dirtyToolIds.contains(entry.key)) {
        merged[entry.key] = entry.value;
      }
    }
    final next = SplitLayoutConfig(
      fractions: Map<String, double>.unmodifiable(merged),
    );
    if (next != state) {
      state = next;
    }
  }

  void hydrate(SplitLayoutConfig config) {
    _hydrated = true;
    if (config != state) state = config;
  }

  /// Lưu tỉ lệ trái cho [toolId] và ghi bền vững qua [LocalConfigStore].
  void setFraction(String toolId, double fraction) {
    _dirtyToolIds.add(toolId);
    _update(state.withFraction(toolId, fraction));
  }

  void setToolFraction(SplitToolKind kind, double fraction) {
    setFraction(kind.id, fraction);
  }

  /// Đưa [toolId] về tỉ lệ mặc định và cập nhật file lưu.
  void resetFraction(String toolId) {
    _dirtyToolIds.add(toolId);
    _update(state.withoutTool(toolId));
  }

  void resetToolFraction(SplitToolKind kind) {
    resetFraction(kind.id);
  }

  /// Đưa mọi công cụ về tỉ lệ mặc định.
  void resetAll() {
    _dirtyToolIds.addAll(state.fractions.keys);
    _update(SplitLayoutConfig.defaults);
  }

  void _update(SplitLayoutConfig next) {
    if (next == state) return;
    state = next;
    unawaited(_persist(next));
  }

  Future<void> _persist(SplitLayoutConfig config) async {
    await LocalConfigStore.writeJson(_fileName, config.toJson());
  }
}
