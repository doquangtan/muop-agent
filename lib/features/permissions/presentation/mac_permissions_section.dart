import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/permissions/data/mac_permissions_repository_impl.dart';
import 'package:muop_agent/features/permissions/domain/mac_permissions_entities.dart';
import 'package:muop_agent/features/permissions/domain/mac_permissions_repository.dart';

/// Card "Quyền macOS" trong tab Máy chủ: trạng thái các quyền của máy chủ và nút cấp quyền / mở Cài đặt.
/// Máy không phải macOS thì card ẩn hoàn toàn.
///
/// Quy tắc: bấm là hiện trạng thái bận ngay; trạng thái chỉ đổi khi máy chủ trả lời; sau mỗi thao tác đọc lại
/// trạng thái thật bằng GET (macOS cập nhật quyền sau khi người dùng bấm trong hộp thoại hoặc Cài đặt).
class MacPermissionsSection extends StatefulWidget {
  const MacPermissionsSection({
    super.key,
    required this.serverAddress,
    this.repository = const MacPermissionsRepositoryImpl(),
  });

  final String serverAddress;
  final MacPermissionsRepository repository;

  @override
  State<MacPermissionsSection> createState() => _MacPermissionsSectionState();
}

enum _BusyKind { request, open }

class _MacPermissionsSectionState extends State<MacPermissionsSection> {
  MacPermissionsReport? _report;
  bool _loading = true;

  /// Lỗi khi tải trạng thái (xóa khi tải được)
  String? _loadError;

  /// Lỗi của thao tác vừa bấm (xóa khi bấm lại). Không bị xóa bởi lần đối soát sau đó.
  String? _actionError;
  String? _busyId;
  _BusyKind? _busyKind;

  /// Tăng mỗi lần tải lại để bỏ kết quả của lần cũ hơn (đổi máy chủ giữa chừng).
  int _epoch = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant MacPermissionsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverAddress != widget.serverAddress) {
      _report = null;
      _load();
    }
  }

  bool get _busy => _busyId != null;

  Future<void> _load() async {
    final epoch = ++_epoch;
    setState(() => _loading = true);
    try {
      final report = await widget.repository.fetchStatus(widget.serverAddress);
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _report = report;
        _loadError = null;
      });
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      setState(() => _loadError = 'Không lấy được trạng thái quyền: $e');
    } finally {
      if (mounted && epoch == _epoch) setState(() => _loading = false);
    }
  }

  Future<void> _act(String id, _BusyKind kind) async {
    if (_busy) return;
    setState(() {
      _busyId = id;
      _busyKind = kind;
      _actionError = null;
    });
    try {
      if (kind == _BusyKind.request) {
        await widget.repository.request(widget.serverAddress, id);
      } else {
        await widget.repository.open(widget.serverAddress, id);
      }
    } catch (e) {
      if (mounted) setState(() => _actionError = '$e');
    } finally {
      if (mounted) {
        setState(() {
          _busyId = null;
          _busyKind = null;
        });
      }
      // Đối soát: lấy trạng thái thật sau thao tác, không tin hộp thoại đã đóng
      await _load();
    }
  }

  @override
  Widget build(BuildContext context) {
    final report = _report;
    // Chưa biết gì và đang tải: hiện dòng chờ. Máy không phải macOS: ẩn card.
    if (report != null && !report.supported) return const SizedBox.shrink();

    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final switchDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 200);

    return Container(
      key: const ValueKey('mac-permissions-card'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Quyền macOS',
                  style: textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton(
                key: const ValueKey('mac-permissions-refresh'),
                onPressed: (_busy || _loading) ? null : _load,
                child: const Text('Kiểm tra lại'),
              ),
            ],
          ),
          Text(
            'Cấp các quyền cho Mướp Agents Server. "Cấp quyền" để macOS hỏi; "Mở Cài đặt" để bật tay.',
            style: textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          for (final message in [_loadError, _actionError])
            if (message != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  message,
                  key: ValueKey(
                    message == _loadError
                        ? 'mac-permissions-load-error'
                        : 'mac-permissions-error',
                  ),
                  style: textTheme.bodySmall?.copyWith(color: scheme.error),
                ),
              ),
          if (report == null && _loading)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(
                children: [
                  const ThrottledSpinner(size: 14),
                  const SizedBox(width: 8),
                  Text('Đang kiểm tra quyền…', style: textTheme.bodySmall),
                ],
              ),
            )
          else if (report != null)
            for (final item in report.items)
              _PermissionRow(
                item: item,
                busyId: _busyId,
                busyKind: _busyKind,
                locked: _busy,
                switchDuration: switchDuration,
                onRequest: () => _act(item.id, _BusyKind.request),
                onOpen: () => _act(item.id, _BusyKind.open),
              ),
        ],
      ),
    );
  }
}

class _PermissionRow extends StatelessWidget {
  const _PermissionRow({
    required this.item,
    required this.busyId,
    required this.busyKind,
    required this.locked,
    required this.switchDuration,
    required this.onRequest,
    required this.onOpen,
  });

  final MacPermissionItem item;
  final String? busyId;
  final _BusyKind? busyKind;
  final bool locked;
  final Duration switchDuration;
  final VoidCallback onRequest;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final textTheme = Theme.of(context).textTheme;
    final isBusyHere = busyId == item.id;
    final requestBusy = isBusyHere && busyKind == _BusyKind.request;
    final openBusy = isBusyHere && busyKind == _BusyKind.open;

    final statusColor = item.granted ? status.success : status.warning;
    final statusLabel = item.granted ? 'Đã cấp' : 'Chưa cấp';

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  item.label,
                  style: textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              AnimatedSwitcher(
                duration: switchDuration,
                child: Container(
                  key: ValueKey('perm-status-${item.id}-${item.granted}'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: statusColor.withAlpha(30),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: statusColor.withAlpha(140)),
                  ),
                  child: Text(
                    statusLabel,
                    style: textTheme.labelSmall?.copyWith(color: statusColor),
                  ),
                ),
              ),
            ],
          ),
          Text(
            item.hint,
            style: textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          if (!item.granted) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              children: [
                if (item.canRequest)
                  FilledButton(
                    key: ValueKey('perm-request-${item.id}'),
                    onPressed: locked ? null : onRequest,
                    child: Text(requestBusy ? 'Đang yêu cầu…' : 'Cấp quyền'),
                  ),
                OutlinedButton(
                  key: ValueKey('perm-open-${item.id}'),
                  onPressed: locked ? null : onOpen,
                  child: Text(openBusy ? 'Đang mở…' : 'Mở Cài đặt'),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
