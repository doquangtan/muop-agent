import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/storage/local_config_store.dart';

/// Các công cụ ở sidebar hỗ trợ mở chia đôi màn hình cạnh khung chat trên desktop.
enum SplitToolKind {
  ssh('ssh', 'SSH', Icons.terminal_rounded),
  docker('docker', 'Docker', Icons.view_in_ar_rounded),
  processes('processes', 'Tiến trình', Icons.monitor_heart_rounded),
  screen('screen', 'Màn hình', Icons.cast_rounded),
  explore('explore', 'Explore', Icons.account_tree_outlined);

  const SplitToolKind(this.id, this.label, this.icon);

  final String id;
  final String label;
  final IconData icon;
}

/// Tuỳ biến các công cụ được phép chia đôi màn hình với chat.
/// Mặc định bật cả 5 công cụ; tắt mục nào thì mục đó mở toàn vùng như cũ.
class SplitToolsConfig {
  const SplitToolsConfig({
    this.ssh = true,
    this.docker = true,
    this.processes = true,
    this.screen = true,
    this.explore = true,
  });

  static const SplitToolsConfig defaults = SplitToolsConfig();

  final bool ssh;
  final bool docker;
  final bool processes;
  final bool screen;
  final bool explore;

  bool isEnabled(SplitToolKind kind) {
    return switch (kind) {
      SplitToolKind.ssh => ssh,
      SplitToolKind.docker => docker,
      SplitToolKind.processes => processes,
      SplitToolKind.screen => screen,
      SplitToolKind.explore => explore,
    };
  }

  int get enabledCount =>
      (ssh ? 1 : 0) +
      (docker ? 1 : 0) +
      (processes ? 1 : 0) +
      (screen ? 1 : 0) +
      (explore ? 1 : 0);

  SplitToolsConfig withTool(SplitToolKind kind, bool enabled) {
    return switch (kind) {
      SplitToolKind.ssh => SplitToolsConfig(
        ssh: enabled,
        docker: docker,
        processes: processes,
        screen: screen,
        explore: explore,
      ),
      SplitToolKind.docker => SplitToolsConfig(
        ssh: ssh,
        docker: enabled,
        processes: processes,
        screen: screen,
        explore: explore,
      ),
      SplitToolKind.processes => SplitToolsConfig(
        ssh: ssh,
        docker: docker,
        processes: enabled,
        screen: screen,
        explore: explore,
      ),
      SplitToolKind.screen => SplitToolsConfig(
        ssh: ssh,
        docker: docker,
        processes: processes,
        screen: enabled,
        explore: explore,
      ),
      SplitToolKind.explore => SplitToolsConfig(
        ssh: ssh,
        docker: docker,
        processes: processes,
        screen: screen,
        explore: enabled,
      ),
    };
  }

  Map<String, dynamic> toJson() => {
    'ssh': ssh,
    'docker': docker,
    'processes': processes,
    'screen': screen,
    'explore': explore,
  };

  factory SplitToolsConfig.fromJson(Map<String, dynamic> json) {
    return SplitToolsConfig(
      ssh: json['ssh'] is bool ? json['ssh'] as bool : true,
      docker: json['docker'] is bool ? json['docker'] as bool : true,
      processes: json['processes'] is bool ? json['processes'] as bool : true,
      screen: json['screen'] is bool ? json['screen'] as bool : true,
      explore: json['explore'] is bool ? json['explore'] as bool : true,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SplitToolsConfig &&
          ssh == other.ssh &&
          docker == other.docker &&
          processes == other.processes &&
          screen == other.screen &&
          explore == other.explore;

  @override
  int get hashCode => Object.hash(ssh, docker, processes, screen, explore);
}

/// Trạng thái tuỳ biến chia đôi màn hình với chat dùng chung toàn app và lưu bền vững.
final splitToolsProvider =
    NotifierProvider<SplitToolsNotifier, SplitToolsConfig>(
      SplitToolsNotifier.new,
    );

class SplitToolsNotifier extends Notifier<SplitToolsConfig> {
  static const String _fileName = 'muop_agent_split_tools_config.json';

  @override
  SplitToolsConfig build() => SplitToolsConfig.defaults;

  /// Nạp cấu hình chia đôi đã lưu bền vững trước khi dựng app.
  static Future<SplitToolsConfig> loadSavedConfig() async {
    final decoded = await LocalConfigStore.readJson(_fileName);
    if (decoded.isEmpty) return SplitToolsConfig.defaults;
    return SplitToolsConfig.fromJson(decoded);
  }

  void hydrate(SplitToolsConfig config) {
    if (config != state) state = config;
  }

  void setToolEnabled(SplitToolKind kind, bool enabled) {
    _update(state.withTool(kind, enabled));
  }

  void toggleTool(SplitToolKind kind) {
    _update(state.withTool(kind, !state.isEnabled(kind)));
  }

  void _update(SplitToolsConfig next) {
    if (next == state) return;
    state = next;
    _persist(next);
  }

  Future<void> _persist(SplitToolsConfig config) async {
    await LocalConfigStore.writeJson(_fileName, config.toJson());
  }
}
