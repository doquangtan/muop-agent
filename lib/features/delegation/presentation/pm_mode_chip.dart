import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/delegation/data/delegation_repository.dart';
import 'package:muop_agent/features/delegation/domain/delegation_models.dart';

/// Chip bật/tắt **PM Mode (Project Manager)** đặt cạnh `PermissionModeChip` trong khung chat.
/// Trạng thái chỉ đổi sau khi máy chủ xác nhận; sau khi đổi thì đối soát lại bằng `GET`.
class PmModeChip extends StatefulWidget {
  const PmModeChip({
    super.key,
    required this.serverAddress,
    required this.conversationId,
    this.repository = const DelegationRepository(),
  });

  final String serverAddress;
  final String conversationId;
  final DelegationRepository repository;

  @override
  State<PmModeChip> createState() => _PmModeChipState();
}

class _PmModeChipState extends State<PmModeChip> {
  bool _loading = false;
  bool _saving = false;
  PmModeStatus? _status;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant PmModeChip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverAddress != widget.serverAddress ||
        oldWidget.conversationId != widget.conversationId) {
      _load();
    }
  }

  Future<void> _load() async {
    if (widget.conversationId.trim().isEmpty) {
      setState(() {
        _status = null;
        _loading = false;
      });
      return;
    }
    setState(() => _loading = true);
    final status = await widget.repository.fetchPmMode(
      widget.serverAddress,
      widget.conversationId,
    );
    if (!mounted) return;
    setState(() {
      _loading = false;
      _status = status;
    });
  }

  Future<void> _toggle() async {
    if (_saving || widget.conversationId.trim().isEmpty) return;
    final current = _status;
    final next = !(current?.enabled ?? false);
    if (next && current != null && !current.featureEnabled) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(
          content: Text(
            'PM Mode đang tắt trong Cài đặt → Điều phối model.',
          ),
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
    final confirmed = await widget.repository.fetchPmMode(
      widget.serverAddress,
      widget.conversationId,
    );
    if (!mounted) return;
    setState(() {
      _saving = false;
      if (confirmed != null) _status = confirmed;
    });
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
        ? 'PM Mode đang BẬT (maxDepth=$maxDepth, sub-agents=$used/$maxSub). Bấm để tắt.'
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
