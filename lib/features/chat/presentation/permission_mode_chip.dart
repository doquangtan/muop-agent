import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/settings/domain/permission_mode_repository.dart';

/// Provider có quyền dùng tool để chỉnh trong khung chat: `claude`, `agy` hoặc `codex`.
/// Model máy phụ (`peer:`) trả `null` vì quyền do máy đó quản lý.
String? permissionProviderOf(String model) {
  if (model.startsWith('claude-cli:')) return 'claude';
  if (model.startsWith('agy:')) return 'agy';
  if (model.startsWith('codex:')) return 'codex';
  return null;
}

/// Công tắc quyền dùng tool, đặt trong khung chat cho Claude, agy và Codex (một widget, mọi nền tảng).
///
/// Hỏi: mỗi tool cần quyền hiện thẻ Cho phép / Từ chối. Toàn quyền: không hỏi từng lệnh.
/// Với agy, quyền là preset toàn cục của hub nên chỉ đọc (đổi ở chỗ khác). Trạng thái chỉ đổi
/// khi máy chủ xác nhận; sau khi lưu thì đọc lại từ máy chủ.
class PermissionModeChip extends StatefulWidget {
  const PermissionModeChip({
    super.key,
    required this.serverAddress,
    required this.provider,
    required this.repository,
    this.connectEvents,
  });

  final String serverAddress;

  /// `claude`, `agy` hoặc `codex`
  final String provider;
  final PermissionModeRepository repository;
  final Stream<void>? connectEvents;

  @override
  State<PermissionModeChip> createState() => _PermissionModeChipState();
}

class _PermissionModeChipState extends State<PermissionModeChip> {
  bool _loading = true;
  bool _failed = false;
  bool _saving = false;
  int _loadSeq = 0;
  PermissionModeState? _state;
  StreamSubscription<void>? _reconnectSub;

  @override
  void initState() {
    super.initState();
    _subscribeReconnect();
    _load();
  }

  @override
  void didUpdateWidget(covariant PermissionModeChip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.connectEvents != widget.connectEvents) {
      _reconnectSub?.cancel();
      _subscribeReconnect();
    }
    if (oldWidget.provider != widget.provider ||
        oldWidget.serverAddress != widget.serverAddress) {
      _load();
    }
  }

  void _subscribeReconnect() {
    final stream = widget.connectEvents ?? AppDependencies.socket.connectEvents;
    _reconnectSub = stream.listen((_) {
      if (!mounted) return;
      unawaited(_load(silent: _state != null));
    });
  }

  @override
  void dispose() {
    _reconnectSub?.cancel();
    super.dispose();
  }

  Future<void> _load({bool silent = false}) async {
    final seq = ++_loadSeq;
    if (!silent) {
      setState(() {
        _loading = true;
        _failed = false;
      });
    }
    final state = await widget.repository.fetch(
      address: widget.serverAddress,
      provider: widget.provider,
    );
    if (!mounted || seq != _loadSeq) return;
    setState(() {
      _loading = false;
      if (state != null || !silent) {
        _state = state;
        _failed = state == null;
      }
    });
  }

  Future<void> _select(bool fullAccess) async {
    final current = _state;
    if (_saving || current == null || !current.editable) return;
    if (fullAccess == current.fullAccess) return;
    setState(() => _saving = true);
    final error = await widget.repository.save(
      address: widget.serverAddress,
      provider: widget.provider,
      fullAccess: fullAccess,
    );
    if (!mounted) return;
    if (error != null) {
      setState(() => _saving = false);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(error), backgroundColor: context.scheme.error),
      );
      return;
    }
    // Máy chủ đã nhận: đọc lại để hiển thị đúng giá trị đang lưu
    final seq = ++_loadSeq;
    final confirmed = await widget.repository.fetch(
      address: widget.serverAddress,
      provider: widget.provider,
    );
    if (!mounted || seq != _loadSeq) return;
    setState(() {
      _saving = false;
      _state = confirmed ?? current.withFullAccess(fullAccess);
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;

    if (_loading) {
      return const SizedBox(
        width: 32,
        height: 32,
        child: Center(child: ThrottledSpinner(size: 14, strokeWidth: 2)),
      );
    }
    if (_failed || _state == null) {
      return IconButton(
        key: const Key('permission-mode-retry'),
        tooltip: 'Không đọc được quyền. Bấm để thử lại',
        onPressed: _load,
        icon: Icon(Icons.shield_outlined, size: 18, color: scheme.error),
      );
    }

    final state = _state!;
    final full = state.fullAccess;
    final color = full ? context.status.warning : scheme.onSurfaceVariant;
    final label = full ? 'Toàn quyền' : 'Hỏi';
    final tooltip = !state.editable
        ? 'Quyền ${widget.provider} chỉ đọc ($label)'
        : widget.provider == 'agy'
        ? 'Quyền agy (cài đặt toàn cục, dùng chung với Antigravity IDE): $label'
        : widget.provider == 'codex'
        ? 'Quyền Codex (ChatGPT): $label'
        : 'Quyền dùng tool: $label';

    final face = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_saving)
          const ThrottledSpinner(size: 14, strokeWidth: 2)
        else
          Icon(
            full ? Icons.verified_user_rounded : Icons.shield_outlined,
            key: const Key('permission-mode-icon'),
            size: 18,
            color: color,
          ),
      ],
    );

    if (!state.editable) {
      return Tooltip(
        message: tooltip,
        child: Padding(
          key: Key('permission-mode-chip-${widget.provider}'),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          child: face,
        ),
      );
    }

    return PopupMenuButton<bool>(
      key: Key('permission-mode-chip-${widget.provider}'),
      tooltip: tooltip,
      enabled: !_saving,
      onSelected: _select,
      itemBuilder: (_) => [
        CheckedPopupMenuItem<bool>(
          key: const Key('permission-mode-ask'),
          value: false,
          checked: !full,
          child: const Text('Hỏi trước khi dùng tool'),
        ),
        CheckedPopupMenuItem<bool>(
          key: const Key('permission-mode-full'),
          value: true,
          checked: full,
          child: const Text('Toàn quyền (không hỏi từng lệnh)'),
        ),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: face,
      ),
    );
  }
}

extension on PermissionModeState {
  PermissionModeState withFullAccess(bool full) =>
      PermissionModeState(fullAccess: full, editable: editable);
}
