import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/settings/data/system_toggles_repository.dart';
import 'package:muop_agent/features/settings/domain/system_toggles_entities.dart';
import 'package:muop_agent/features/ssh/domain/ssh_entities.dart';
import 'package:muop_agent/features/ssh/presentation/ssh_password_dialog.dart';

/// Hàm mở hộp thoại nhập mật khẩu sudo/ssh. Có thể thay thế trong widget test.
typedef SystemTogglePasswordPrompt =
    Future<SshPasswordInput?> Function(
      BuildContext context, {
      required String hostName,
      required String address,
      String? hint,
      String kind,
    });

/// Card "Cài đặt máy chủ" chứa các công tắc bật/tắt hệ thống (Chia sẻ màn hình, uinput, Wake-on-LAN).
///
/// Tuân thủ AGENTS.md mục 00:
/// - Phản hồi bận ngay trong 1 khung hình (spinner + "Đang bật…/Đang tắt…", khóa các công tắc).
/// - Không đổi giá trị công tắc lạc quan trước khi máy chủ xác nhận.
/// - Chuyển trạng thái tại chỗ bằng [AnimatedSwitcher] / [AnimatedSize] tôn trọng giảm chuyển động.
/// - Luôn đối soát lại bằng `GET` sau mỗi thao tác và không bao giờ kẹt trạng thái bận khi lỗi.
class ServerSystemTogglesSection extends StatefulWidget {
  const ServerSystemTogglesSection({
    super.key,
    required this.serverAddress,
    this.isConnected = true,
    this.repository = const SystemTogglesRepositoryImpl(),
    this.onWakeInfoChanged,
    this.passwordPrompt,
  });

  final String serverAddress;
  final bool isConnected;
  final SystemTogglesRepository repository;
  final VoidCallback? onWakeInfoChanged;
  final SystemTogglePasswordPrompt? passwordPrompt;

  @override
  State<ServerSystemTogglesSection> createState() =>
      _ServerSystemTogglesSectionState();
}

class _ServerSystemTogglesSectionState
    extends State<ServerSystemTogglesSection> {
  static const _maxPasswordAttempts = 5;

  SystemTogglesStatus? _status;
  bool _loading = false;
  String? _loadError;
  String? _actionError;
  String? _busyId;
  bool? _busyTarget;

  /// Tăng mỗi lần tải lại hoặc đổi máy chủ để bỏ qua kết quả mạng cũ.
  int _epoch = 0;

  bool get _anyBusy => _busyId != null;
  bool get _hasAddress => widget.serverAddress.trim().isNotEmpty;

  @override
  void initState() {
    super.initState();
    if (widget.isConnected && _hasAddress) {
      _load();
    }
  }

  @override
  void didUpdateWidget(covariant ServerSystemTogglesSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverAddress != widget.serverAddress) {
      _epoch++;
      _status = null;
      _loadError = null;
      _actionError = null;
      _busyId = null;
      _busyTarget = null;
      _loading = false;
      if (widget.isConnected && _hasAddress) {
        _load();
      }
    } else if (!oldWidget.isConnected && widget.isConnected && _hasAddress) {
      _load();
    }
  }

  Future<void> _load() async {
    if (!_hasAddress) return;
    final epoch = ++_epoch;
    setState(() => _loading = true);
    try {
      final status = await widget.repository.fetchStatus(widget.serverAddress);
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _status = status;
        _loadError = null;
      });
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      setState(() => _loadError = _formatError('Không tải được cài đặt', e));
    } finally {
      if (mounted && epoch == _epoch) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _reconcile(int expectedEpoch) async {
    if (!mounted || expectedEpoch != _epoch || !_hasAddress) return;
    try {
      final status = await widget.repository.fetchStatus(widget.serverAddress);
      if (!mounted || expectedEpoch != _epoch) return;
      setState(() {
        _status = status;
        _loadError = null;
      });
    } catch (e) {
      if (!mounted || expectedEpoch != _epoch) return;
      setState(() {
        _loadError = _formatError('Không đối soát được cài đặt', e);
      });
    }
  }

  Future<void> _toggle(SystemToggleItem item, bool next) async {
    if (_anyBusy || !item.supported || !_hasAddress) return;
    final epoch = _epoch;
    setState(() {
      _busyId = item.id;
      _busyTarget = next;
      _actionError = null;
    });

    final prompt = widget.passwordPrompt ?? showSshPasswordDialog;
    String? password;
    var savePassword = false;

    try {
      for (var attempt = 0; attempt < _maxPasswordAttempts; attempt++) {
        final res = await widget.repository.setToggle(
          widget.serverAddress,
          id: item.id,
          enabled: next,
          password: password,
          savePassword: savePassword,
        );
        if (!mounted || epoch != _epoch) return;

        if (res.status != null) {
          setState(() => _status = res.status);
        }

        if (res.needsPassword) {
          final input = await prompt(
            context,
            hostName: item.label,
            address: widget.serverAddress,
            hint: res.error,
            kind: res.passwordKind ?? 'sudo',
          );
          if (!mounted || epoch != _epoch) return;
          if (input == null) {
            break;
          }
          password = input.password;
          savePassword = input.save;
          continue;
        }

        if (!res.ok) {
          setState(() {
            _actionError = res.error ?? 'Không thể cập nhật cài đặt.';
          });
          break;
        }

        if (item.id == 'wol') {
          widget.onWakeInfoChanged?.call();
        }
        break;
      }
    } catch (e) {
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _actionError = _formatError('Không thể cập nhật cài đặt', e);
      });
    } finally {
      if (mounted && epoch == _epoch) {
        await _reconcile(epoch);
      }
      if (mounted && epoch == _epoch) {
        setState(() {
          _busyId = null;
          _busyTarget = null;
        });
      }
    }
  }

  String _formatError(String prefix, Object error) {
    if (error is SystemTogglesException) {
      return '$prefix: ${error.message}';
    }
    return '$prefix: $error';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final statusColors = context.status;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = reduceMotionOf(context);
    final switchDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 180);
    final status = _status;
    final canRefresh =
        !_anyBusy && !_loading && widget.isConnected && _hasAddress;

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_loadError != null)
          Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 6),
            child: Text(
              _loadError!,
              key: const ValueKey('system-toggles-load-error'),
              style: textTheme.bodySmall?.copyWith(color: scheme.error),
            ),
          ),
        if (_actionError != null)
          Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 6),
            child: Text(
              _actionError!,
              key: const ValueKey('system-toggles-error'),
              style: textTheme.bodySmall?.copyWith(color: scheme.error),
            ),
          ),
        if (status == null && (!widget.isConnected || !_hasAddress))
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              'Chờ kết nối máy chủ để tải cài đặt hệ thống.',
              key: const ValueKey('system-toggles-waiting-connection'),
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          )
        else if (status == null && _loading)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(
              key: const ValueKey('system-toggles-loading'),
              children: [
                const ThrottledSpinner(size: 14),
                const SizedBox(width: 8),
                Text(
                  'Đang tải cài đặt hệ thống…',
                  style: textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          )
        else if (status != null && status.items.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              'Chưa có cài đặt hệ thống khả dụng.',
              key: const ValueKey('system-toggles-empty'),
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          )
        else if (status != null)
          for (var i = 0; i < status.items.length; i++) ...[
            if (i > 0) Divider(height: 1, color: scheme.outlineVariant),
            _SystemToggleRow(
              item: status.items[i],
              isBusyHere: _busyId == status.items[i].id,
              busyTarget: _busyTarget ?? false,
              anyBusy: _anyBusy,
              switchDuration: switchDuration,
              onChanged: (next) => _toggle(status.items[i], next),
            ),
          ],
      ],
    );

    return Container(
      key: const ValueKey('server-system-toggles-card'),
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
                child: Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      'Cài đặt máy chủ',
                      style: textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (status?.hasSavedSudoPassword == true)
                      _StatusBadge(
                        key: const ValueKey('system-toggles-saved-sudo-badge'),
                        label: 'Đã lưu mật khẩu sudo',
                        color: statusColors.success,
                      ),
                  ],
                ),
              ),
              TextButton(
                key: const ValueKey('system-toggles-refresh'),
                onPressed: canRefresh ? _load : null,
                child: const Text('Kiểm tra lại'),
              ),
            ],
          ),
          // Tránh truyền Duration.zero cho AnimatedSize (gây lỗi RenderAnimatedSize trên Flutter).
          if (reduceMotion)
            body
          else
            AnimatedSize(
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: body,
            ),
        ],
      ),
    );
  }
}

class _SystemToggleRow extends StatelessWidget {
  const _SystemToggleRow({
    required this.item,
    required this.isBusyHere,
    required this.busyTarget,
    required this.anyBusy,
    required this.switchDuration,
    required this.onChanged,
  });

  final SystemToggleItem item;
  final bool isBusyHere;
  final bool busyTarget;
  final bool anyBusy;
  final Duration switchDuration;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final statusColors = context.status;
    final textTheme = Theme.of(context).textTheme;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      item.label,
                      style: textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (item.requiresSudo)
                      _StatusBadge(
                        label: 'Cần sudo',
                        color: statusColors.warning,
                      ),
                    if (item.state == 'outdated')
                      _StatusBadge(
                        label: 'Bản cũ',
                        color: statusColors.warning,
                      ),
                    if (!item.supported)
                      _StatusBadge(
                        label: 'Không hỗ trợ',
                        color: scheme.onSurfaceVariant,
                      ),
                  ],
                ),
                if (item.description.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    item.description,
                    style: textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
                if (item.detail.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    item.detail,
                    style: textTheme.labelSmall?.copyWith(
                      color: item.state == 'error'
                          ? scheme.error
                          : scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 12),
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 36),
            child: Center(
              child: AnimatedSwitcher(
                duration: switchDuration,
                child: isBusyHere
                    ? Row(
                        key: ValueKey('system-toggle-busy-${item.id}'),
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const ThrottledSpinner(size: 16, strokeWidth: 2),
                          const SizedBox(width: 8),
                          Text(
                            busyTarget ? 'Đang bật…' : 'Đang tắt…',
                            style: textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      )
                    : Switch(
                        key: ValueKey('system-toggle-switch-${item.id}'),
                        value: item.enabled,
                        onChanged: (!item.supported || anyBusy)
                            ? null
                            : onChanged,
                      ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({super.key, required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withAlpha(30),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withAlpha(140)),
      ),
      child: Text(
        label,
        style: textTheme.labelSmall?.copyWith(color: color),
      ),
    );
  }
}
