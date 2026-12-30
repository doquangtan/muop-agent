import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';

/// Chip bật/tắt **PM Mode (Project Manager)** đặt cạnh `PermissionModeChip` trong khung chat.
/// Trạng thái chỉ đổi sau khi máy chủ xác nhận; tự đối soát khi có `pm:event`, `delegation:updated`
/// (debounce 300ms), khi socket kết nối lại, và sau khi bật/tắt. Không polling.
class PmModeChip extends StatefulWidget {
  const PmModeChip({
    super.key,
    required this.serverAddress,
    required this.conversationId,
    this.repository = const DelegationRepository(),
    this.eventStream,
    this.delegationStream,
    this.connectEvents,
    this.onStatusChanged,
    this.refreshDebounce = const Duration(milliseconds: 300),
  });

  final String serverAddress;
  final String conversationId;
  final DelegationRepository repository;
  final Stream<dynamic>? eventStream;
  final Stream<dynamic>? delegationStream;
  final Stream<void>? connectEvents;

  /// Báo cho khung chat khi trạng thái PM Mode (gồm `lock`) vừa được server xác nhận.
  final ValueChanged<PmModeStatus?>? onStatusChanged;

  /// Thời gian gom sự kiện realtime trước khi gọi lại `GET /api/delegation/pm-mode`.
  final Duration refreshDebounce;

  @override
  State<PmModeChip> createState() => _PmModeChipState();
}

class _PmModeChipState extends State<PmModeChip> {
  bool _loading = false;
  bool _saving = false;
  int _loadSeq = 0;
  PmModeStatus? _status;
  String _subscribedFilterKey = '';
  Timer? _debounceTimer;
  StreamSubscription<PmEvent>? _pmEventSub;
  StreamSubscription<Map<String, dynamic>>? _delegationSub;
  StreamSubscription<void>? _reconnectSub;

  Set<String> get _filterIds {
    final ids = <String>{};
    final cid = widget.conversationId.trim();
    if (cid.isNotEmpty) ids.add(cid);
    final root = _status?.rootConversationId.trim() ?? '';
    if (root.isNotEmpty) ids.add(root);
    return ids;
  }

  String _computeFilterKey(Set<String> ids) {
    final sorted = ids.toList()..sort();
    return sorted.join('|');
  }

  @override
  void initState() {
    super.initState();
    _subscribeReconnect();
    _subscribeRealtimeEvents();
    _load();
  }

  @override
  void didUpdateWidget(covariant PmModeChip oldWidget) {
    super.didUpdateWidget(oldWidget);
    final streamsChanged =
        oldWidget.eventStream != widget.eventStream ||
        oldWidget.delegationStream != widget.delegationStream ||
        oldWidget.repository != widget.repository;
    if (oldWidget.connectEvents != widget.connectEvents ||
        oldWidget.repository != widget.repository) {
      _reconnectSub?.cancel();
      _subscribeReconnect();
    }
    if (oldWidget.serverAddress != widget.serverAddress ||
        oldWidget.conversationId != widget.conversationId) {
      _debounceTimer?.cancel();
      _status = null;
      _subscribeRealtimeEvents(force: true);
      _load();
      return;
    }
    if (streamsChanged) {
      _subscribeRealtimeEvents(force: true);
    }
  }

  void _subscribeReconnect() {
    _reconnectSub = widget.repository
        .watchReconnect(connectEvents: widget.connectEvents)
        .listen((_) {
          if (!mounted) return;
          _debounceTimer?.cancel();
          unawaited(_load(silent: _status != null));
        });
  }

  void _subscribeRealtimeEvents({bool force = false}) {
    final ids = _filterIds;
    final key = _computeFilterKey(ids);
    if (!force && key == _subscribedFilterKey) return;
    _pmEventSub?.cancel();
    _pmEventSub = null;
    _delegationSub?.cancel();
    _delegationSub = null;
    _subscribedFilterKey = key;
    if (ids.isEmpty) return;

    _pmEventSub = widget.repository
        .watchPmEventsForConversations(
          conversationIds: ids,
          rawStream: widget.eventStream,
        )
        .listen((_) {
          if (!mounted) return;
          _scheduleRefresh();
        });
    _delegationSub = widget.repository
        .watchDelegationUpdates(
          conversationIds: ids,
          rawStream: widget.delegationStream,
        )
        .listen((_) {
          if (!mounted) return;
          _scheduleRefresh();
        });
  }

  void _scheduleRefresh() {
    if (!mounted || widget.conversationId.trim().isEmpty) return;
    _debounceTimer?.cancel();
    _debounceTimer = Timer(widget.refreshDebounce, () {
      if (!mounted) return;
      unawaited(_load(silent: _status != null));
    });
  }

  @override
  void dispose() {
    _debounceTimer?.cancel();
    _pmEventSub?.cancel();
    _delegationSub?.cancel();
    _reconnectSub?.cancel();
    super.dispose();
  }

  Future<void> _load({bool silent = false}) async {
    final seq = ++_loadSeq;
    if (widget.conversationId.trim().isEmpty) {
      setState(() {
        _status = null;
        _loading = false;
      });
      _subscribeRealtimeEvents();
      widget.onStatusChanged?.call(null);
      return;
    }
    if (!silent) {
      setState(() => _loading = true);
    }
    final status = await widget.repository.fetchPmMode(
      widget.serverAddress,
      widget.conversationId,
    );
    if (!mounted || seq != _loadSeq) return;
    setState(() {
      _loading = false;
      if (status != null || !silent) _status = status;
    });
    _subscribeRealtimeEvents();
    if (status != null || !silent) {
      widget.onStatusChanged?.call(_status);
    }
  }

  Future<void> _toggle() async {
    if (_saving || widget.conversationId.trim().isEmpty) return;
    final current = _status;
    final next = !(current?.enabled ?? false);
    if (next && current != null && !current.featureEnabled) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
          content: Text('PM Mode đang tắt trong Cài đặt → Điều phối model.'),
        ),
      );
      return;
    }
    setState(() => _saving = true);
    final err = await widget.repository.setPmMode(
      widget.serverAddress,
      conversationId: widget.conversationId,
      enabled: next,
    );
    if (!mounted) return;
    if (err != null) {
      setState(() => _saving = false);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(err), backgroundColor: context.scheme.error),
      );
      return;
    }
    final seq = ++_loadSeq;
    final confirmed = await widget.repository.fetchPmMode(
      widget.serverAddress,
      widget.conversationId,
    );
    if (!mounted || seq != _loadSeq) return;
    setState(() {
      _saving = false;
      if (confirmed != null) _status = confirmed;
    });
    _subscribeRealtimeEvents();
    if (confirmed != null) {
      widget.onStatusChanged?.call(confirmed);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.conversationId.trim().isEmpty) return const SizedBox.shrink();
    final scheme = context.scheme;
    final enabled = _status?.enabled == true;
    final used = _status?.usedSubagents ?? 0;
    final maxSub = _status?.maxSubagents ?? 0;
    final maxDepth = _status?.maxDepth ?? 1;
    final tooltip = enabled
        ? 'PM Mode đang BẬT (maxDepth=$maxDepth, slot sub-agent đang giữ=$used/$maxSub). Bấm để tắt.'
        : 'Bật PM Mode: model đóng vai Project Manager, tự phân rã và giao task qua MCP delegate_*.';

    return Tooltip(
      message: tooltip,
      child: InkWell(
        key: const Key('pm-mode-chip'),
        borderRadius: BorderRadius.circular(14),
        onTap: (_loading || _saving) ? null : _toggle,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          margin: const EdgeInsets.symmetric(horizontal: 2),
          decoration: BoxDecoration(
            color: enabled
                ? scheme.primaryContainer
                : scheme.surfaceContainerHighest.withValues(alpha: 0.45),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: enabled
                  ? scheme.primary.withValues(alpha: 0.6)
                  : Colors.transparent,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_saving || _loading)
                const SizedBox(
                  width: 12,
                  height: 12,
                  child: ThrottledSpinner(strokeWidth: 1.8),
                )
              else
                Icon(
                  Icons.account_tree_rounded,
                  size: 14,
                  color: enabled
                      ? scheme.onPrimaryContainer
                      : scheme.onSurfaceVariant,
                ),
              const SizedBox(width: 4),
              Text(
                enabled && maxSub > 0 ? 'PM $used/$maxSub' : 'PM',
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: enabled
                      ? scheme.onPrimaryContainer
                      : scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}


/// Nút bật PM Mode cho chat MỚI (chưa có conversation): chỉ giữ lựa chọn cục bộ ở bản nháp, lượt đầu gửi
/// `pmMode: true` và máy chủ lưu trạng thái cho conversation vừa tạo (sau đó [PmModeChip] thay thế).
/// Hỏi máy chủ một lần xem tính năng PM có bật trong Cài đặt không; tắt thì báo ngay thay vì bật giả.
class NewChatPmModeChip extends StatefulWidget {
  const NewChatPmModeChip({
    super.key,
    required this.serverAddress,
    required this.enabled,
    required this.onChanged,
    this.repository = const DelegationRepository(),
  });

  final String serverAddress;
  final bool enabled;
  final ValueChanged<bool> onChanged;
  final DelegationRepository repository;

  @override
  State<NewChatPmModeChip> createState() => _NewChatPmModeChipState();
}

class _NewChatPmModeChipState extends State<NewChatPmModeChip> {
  bool _loading = true;

  /// `null` = chưa biết (lỗi mạng): vẫn cho bật, máy chủ quyết định lúc gửi.
  bool? _featureEnabled;
  int _seq = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant NewChatPmModeChip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverAddress != widget.serverAddress) _load();
  }

  Future<void> _load() async {
    final seq = ++_seq;
    setState(() => _loading = true);
    final featureEnabled = await widget.repository.fetchPmFeatureEnabled(
      widget.serverAddress,
    );
    if (!mounted || seq != _seq) return;
    setState(() {
      _loading = false;
      _featureEnabled = featureEnabled;
    });
  }

  void _toggle() {
    final next = !widget.enabled;
    if (next && _featureEnabled == false) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
          content: Text('PM Mode đang tắt trong Cài đặt → Điều phối model.'),
        ),
      );
      return;
    }
    widget.onChanged(next);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final on = widget.enabled;
    final unavailable = _featureEnabled == false;
    final fg = on ? scheme.onPrimaryContainer : scheme.onSurfaceVariant;
    final tooltip = unavailable
        ? 'PM Mode đang tắt trong Cài đặt → Điều phối model.'
        : on
        ? 'Chat mới sẽ chạy ở PM Mode: model đóng vai Project Manager, tự phân rã và giao task. Bấm để tắt.'
        : 'Bật PM Mode cho chat mới: model đóng vai Project Manager, tự phân rã và giao task qua MCP delegate_*.';
    return Tooltip(
      message: tooltip,
      child: InkWell(
        key: const Key('new-chat-pm-mode-chip'),
        borderRadius: BorderRadius.circular(14),
        onTap: _loading ? null : _toggle,
        child: AnimatedContainer(
          duration: reduceMotionOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 160),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          margin: const EdgeInsets.symmetric(horizontal: 2),
          decoration: BoxDecoration(
            color: on
                ? scheme.primaryContainer
                : scheme.surfaceContainerHighest.withValues(
                    alpha: unavailable ? 0.25 : 0.45,
                  ),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: on
                  ? scheme.primary.withValues(alpha: 0.6)
                  : Colors.transparent,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_loading)
                const SizedBox(
                  width: 12,
                  height: 12,
                  child: ThrottledSpinner(strokeWidth: 1.8),
                )
              else
                Icon(Icons.account_tree_rounded, size: 14, color: fg),
              const SizedBox(width: 4),
              Text(
                on ? 'PM · chat mới' : 'PM',
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                  color: unavailable ? fg.withValues(alpha: 0.55) : fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
