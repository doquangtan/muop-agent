import 'dart:async';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/chat/presentation/run_command_dialog.dart';
import 'package:muop_agent/features/connection/domain/connection_repository.dart';
import 'package:muop_agent/features/connection/domain/saved_servers.dart';

/// Thời gian chờ máy thức dậy qua sự kiện socket reconnect trước khi báo lỗi.
const Duration kWakeWaitTimeout = Duration(seconds: 90);

/// Lệnh bash bật Wake-on-LAN trên Linux (tự tìm kết nối Ethernet đang hoạt động và áp dụng bằng sudo).
const String kLinuxWolCommand =
    'c=\$(nmcli -t -f NAME,TYPE con show --active | awk -F: \'\$2=="802-3-ethernet"{print \$1; exit}\') && sudo nmcli con modify "\$c" 802-3-ethernet.wake-on-lan magic && sudo nmcli con up "\$c"';

/// Dựng lệnh bash bật Wake-on-LAN trên Linux theo tên card mạng nếu đã biết (ví dụ `enp5s0`).
String buildLinuxWolCommand({String? nicName}) {
  final nic = (nicName ?? '').trim();
  if (nic.isNotEmpty && RegExp(r'^[a-zA-Z0-9._-]+$').hasMatch(nic)) {
    return 'c=\$(nmcli -t -f NAME,DEVICE con show --active | awk -F: \'\$2=="$nic"{print \$1; exit}\') && sudo nmcli con modify "\$c" 802-3-ethernet.wake-on-lan magic && sudo nmcli con up "\$c"';
  }
  return kLinuxWolCommand;
}

/// Lệnh bash bật Wake-on-LAN trên macOS (người dùng tự nhập mật khẩu sudo).
const String kMacOsWolCommand = 'sudo pmset -a womp 1';

typedef WolCommandRunner =
    Future<void> Function(
      BuildContext context,
      String serverAddress,
      String command,
    );

Future<void> _defaultRunWolCommand(
  BuildContext context,
  String serverAddress,
  String command,
) => showRunCommandDialog(
  context,
  serverAddress: serverAddress,
  command: command,
);

/// Trạng thái tại chỗ của thao tác đánh thức máy.
enum WakeButtonPhase {
  idle,
  sending,
  waitingForWake,
  wokeUp,
  failed,
}

/// Nút và vùng trạng thái đánh thức máy từ xa (Wake-on-LAN) đặt trên thẻ máy đã lưu.
///
/// Tuân thủ nguyên tắc UI/UX:
/// - Bấm là hiện ngay 'Đang gửi tín hiệu đánh thức…' và khóa nút trong 1 khung hình.
/// - Chờ máy dậy hoàn toàn qua sự kiện `socketConnectionStream` (không polling REST).
/// - Quá 90 giây không dậy: tắt trạng thái bận, mở khóa nút và báo lỗi rõ bằng tiếng Việt.
/// - Chuyển trạng thái tại chỗ với `AnimatedSize` / `AnimatedSwitcher`, tôn trọng `reduceMotionOf`.
class WakeServerButton extends StatefulWidget {
  const WakeServerButton({
    super.key,
    required this.server,
    required this.socketConnectionStream,
    required this.onSendWake,
    this.isConnected = false,
    this.onWaitForReconnect,
    this.onWokeUp,
    this.wakeTimeout = kWakeWaitTimeout,
    this.buttonKey = const Key('wake-server-btn'),
  });

  final SavedServer server;
  final Stream<bool> socketConnectionStream;
  final Future<WakeSendResult> Function() onSendWake;

  /// Máy này hiện đang kết nối Socket.IO hay không.
  final bool isConnected;

  /// Gọi sau khi đã gửi tín hiệu thành công để đảm bảo socket đang nối tới máy đích.
  final VoidCallback? onWaitForReconnect;

  /// Gọi khi nhận sự kiện socket reconnect thành công để đối soát trạng thái từ máy chủ.
  final VoidCallback? onWokeUp;

  final Duration wakeTimeout;
  final Key buttonKey;

  @override
  State<WakeServerButton> createState() => _WakeServerButtonState();
}

class _WakeServerButtonState extends State<WakeServerButton> {
  WakeButtonPhase _phase = WakeButtonPhase.idle;
  String _statusText = '';
  bool _timedOut = false;
  StreamSubscription<bool>? _reconnectSub;
  Timer? _timeoutTimer;

  bool get _isBusy =>
      _phase == WakeButtonPhase.sending ||
      _phase == WakeButtonPhase.waitingForWake;

  @override
  void didUpdateWidget(covariant WakeServerButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Khi máy kết nối lại thành công trong lúc đang chờ dậy, chuyển sang trạng thái đã dậy.
    if (!oldWidget.isConnected &&
        widget.isConnected &&
        _phase == WakeButtonPhase.waitingForWake) {
      _markWokeUp();
    } else if (oldWidget.isConnected &&
        !widget.isConnected &&
        _phase == WakeButtonPhase.wokeUp) {
      // Máy ngủ/mất kết nối lại: mở lại nút Đánh thức.
      setState(() {
        _phase = WakeButtonPhase.idle;
        _statusText = '';
        _timedOut = false;
      });
    }
  }

  @override
  void dispose() {
    _cancelWait();
    super.dispose();
  }

  void _cancelWait() {
    _reconnectSub?.cancel();
    _reconnectSub = null;
    _timeoutTimer?.cancel();
    _timeoutTimer = null;
  }

  Future<void> _handleWakeTap() async {
    if (_isBusy || !widget.server.hasMac) return;
    _cancelWait();

    // Phản hồi ngay trong 1 khung hình trước khi đợi mạng.
    setState(() {
      _phase = WakeButtonPhase.sending;
      _statusText = '';
      _timedOut = false;
    });

    WakeSendResult result;
    try {
      result = await widget.onSendWake();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _phase = WakeButtonPhase.failed;
        _statusText = 'Không thể gửi tín hiệu đánh thức: $e';
      });
      return;
    }

    if (!mounted) return;
    if (!result.ok) {
      setState(() {
        _phase = WakeButtonPhase.failed;
        _statusText = result.errorMessage.trim().isNotEmpty
            ? result.errorMessage.trim()
            : 'Không thể gửi tín hiệu đánh thức';
      });
      return;
    }

    widget.onWaitForReconnect?.call();

    // Bắt đầu chờ máy dậy qua sự kiện socket reconnect (không polling REST).
    setState(() {
      _phase = WakeButtonPhase.waitingForWake;
      _statusText = result.path == WakeSendPath.relayServer
          ? 'Đã gửi qua máy chủ trong mạng LAN. Tự nhận khi máy kết nối lại (tối đa 90 giây).'
          : 'Đã gửi tín hiệu đánh thức. Tự nhận khi máy kết nối lại (tối đa 90 giây).';
    });

    _reconnectSub = widget.socketConnectionStream.listen((connected) {
      if (!mounted || !connected) return;
      if (_phase == WakeButtonPhase.waitingForWake) {
        _markWokeUp();
      }
    });

    _timeoutTimer = Timer(widget.wakeTimeout, () {
      if (!mounted || _phase != WakeButtonPhase.waitingForWake) return;
      _cancelWait();
      setState(() {
        _phase = WakeButtonPhase.failed;
        _timedOut = true;
        _statusText =
            'Không thấy máy phản hồi sau 90 giây. Nguyên nhân thường gặp: '
            'Wake-on-LAN chưa bật trong BIOS/hệ điều hành, máy đã tắt nguồn hoàn toàn '
            'hoặc Mac không ở chế độ ngủ.';
      });
    });
  }

  void _markWokeUp() {
    _cancelWait();
    if (!mounted) return;
    setState(() {
      _phase = WakeButtonPhase.wokeUp;
      _timedOut = false;
      _statusText = 'Máy đã dậy';
    });
    widget.onWokeUp?.call();
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = reduceMotionOf(context);
    final animDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 180);
    final showChecklist =
        widget.server.needsWolChecklist || _timedOut;

    // Máy đã kết nối và không vừa mới đánh thức: không hiện nút đánh thức,
    // chỉ hiện danh sách kiểm WoL nếu wolHint là disabled/unknown.
    if (widget.isConnected && _phase != WakeButtonPhase.wokeUp) {
      if (!widget.server.needsWolChecklist) {
        return const SizedBox.shrink();
      }
      return Padding(
        padding: const EdgeInsets.only(top: 6),
        child: WolChecklistCard(
          wolHint: widget.server.wolHint ?? 'unknown',
          platform: widget.server.platform,
          nicName: widget.server.nicName,
          serverAddress: widget.server.address,
          isConnected: widget.isConnected,
        ),
      );
    }

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!widget.server.hasMac && !widget.isConnected)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.info_outline_rounded,
                  size: 14,
                  color: context.scheme.onSurfaceVariant,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    kWakeMissingMacMessage,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: context.scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          )
        else if (!widget.isConnected) ...[
          const SizedBox(height: 6),
          OutlinedButton.icon(
            key: widget.buttonKey,
            onPressed: _isBusy ? null : _handleWakeTap,
            icon: _isBusy
                ? const ThrottledSpinner(size: 14, strokeWidth: 2)
                : const Icon(Icons.power_settings_new_rounded, size: 16),
            label: Text(_buttonLabel),
          ),
        ],
        AnimatedSwitcher(
          duration: animDuration,
          child: _statusText.isEmpty
              ? const SizedBox.shrink(key: ValueKey('wake-status-empty'))
              : Padding(
                  key: ValueKey('wake-status-${_phase.name}-$_statusText'),
                  padding: const EdgeInsets.only(top: 6),
                  child: _buildStatusBanner(context),
                ),
        ),
        if (showChecklist) ...[
          const SizedBox(height: 8),
          WolChecklistCard(
            wolHint: widget.server.wolHint ?? 'unknown',
            platform: widget.server.platform,
            nicName: widget.server.nicName,
            serverAddress: widget.server.address,
            isConnected: widget.isConnected,
          ),
        ],
      ],
    );

    if (reduceMotion) return content;

    return AnimatedSize(
      duration: animDuration,
      curve: Curves.easeOutCubic,
      alignment: Alignment.topLeft,
      child: content,
    );
  }

  String get _buttonLabel => switch (_phase) {
    WakeButtonPhase.sending => 'Đang gửi tín hiệu đánh thức…',
    WakeButtonPhase.waitingForWake => 'Đang chờ máy dậy…',
    WakeButtonPhase.idle ||
    WakeButtonPhase.wokeUp ||
    WakeButtonPhase.failed => 'Đánh thức',
  };

  Widget _buildStatusBanner(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final Color accent;
    final IconData icon;
    switch (_phase) {
      case WakeButtonPhase.wokeUp:
        accent = status.success;
        icon = Icons.check_circle_rounded;
      case WakeButtonPhase.failed:
        accent = scheme.error;
        icon = Icons.error_outline_rounded;
      case WakeButtonPhase.sending:
      case WakeButtonPhase.waitingForWake:
        accent = scheme.primary;
        icon = Icons.sensors_rounded;
      case WakeButtonPhase.idle:
        accent = scheme.onSurfaceVariant;
        icon = Icons.info_outline_rounded;
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: accent.withValues(alpha: 0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: _isBusy
                ? ThrottledSpinner(size: 14, strokeWidth: 2, color: accent)
                : Icon(icon, size: 15, color: accent),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _statusText,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: accent,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Thẻ kiểm tra và bật Wake-on-LAN trên máy đích (tương tự thẻ cài đặt uinput Linux):
/// hiển thị trạng thái, lệnh bash chạy trực tiếp, nút "Sao chép" và nút "Chạy"
/// (mở terminal của máy chủ để người dùng tự nhập mật khẩu sudo), sau đó đối soát lại trạng thái.
class WolChecklistCard extends StatefulWidget {
  const WolChecklistCard({
    super.key,
    required this.wolHint,
    this.platform,
    this.nicName,
    this.serverAddress,
    this.isConnected = false,
    this.onRefreshStatus,
    this.onRunCommand = _defaultRunWolCommand,
  });

  final String wolHint;

  /// `'linux'` | `'macos'` | null (hiện cả hai nếu chưa rõ hệ điều hành)
  final String? platform;
  final String? nicName;
  final String? serverAddress;
  final bool isConnected;
  final Future<void> Function()? onRefreshStatus;
  final WolCommandRunner onRunCommand;

  @override
  State<WolChecklistCard> createState() => _WolChecklistCardState();
}

class _WolChecklistCardState extends State<WolChecklistCard> {
  String? _copiedCommand;
  Timer? _copiedResetTimer;
  String? _runningCommand;
  bool _refreshing = false;
  String? _actionError;

  bool get _busy => _runningCommand != null || _refreshing;

  @override
  void dispose() {
    _copiedResetTimer?.cancel();
    super.dispose();
  }

  Future<void> _copyCommand(String command) async {
    await Clipboard.setData(ClipboardData(text: command));
    if (!mounted) return;
    _copiedResetTimer?.cancel();
    setState(() => _copiedCommand = command);
    _copiedResetTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copiedCommand = null);
    });
  }

  Future<void> _refresh() async {
    final refresh = widget.onRefreshStatus;
    if (refresh == null || _busy || !widget.isConnected) return;
    setState(() {
      _refreshing = true;
      _actionError = null;
    });
    try {
      await refresh();
    } catch (e) {
      if (mounted) {
        final msg = e is StateError ? e.message.trim() : '$e';
        setState(() {
          _actionError = msg.isNotEmpty
              ? msg
              : 'Không kiểm tra lại được trạng thái Wake-on-LAN.';
        });
      }
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _runCommand(String command) async {
    final addr = (widget.serverAddress ?? '').trim();
    if (_busy || !widget.isConnected || addr.isEmpty) return;
    // Quy tắc 00.1 & 00.6: phản hồi ngay trong 1 khung hình và khóa nút chống bấm đúp
    setState(() {
      _runningCommand = command;
      _actionError = null;
    });
    try {
      await widget.onRunCommand(context, addr, command);
    } catch (e) {
      if (mounted) {
        final msg = e is StateError ? e.message.trim() : '$e';
        setState(() {
          _actionError = msg.isNotEmpty
              ? msg
              : 'Không mở được terminal để chạy lệnh Wake-on-LAN.';
        });
      }
    } finally {
      if (mounted) {
        setState(() => _runningCommand = null);
        // Quy tắc 00.4: đối soát trạng thái thật từ máy chủ sau khi terminal đóng
        await _refresh();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final statusColors = context.status;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = reduceMotionOf(context);
    final animDuration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 180);

    final normalizedPlatform = (widget.platform ?? '').trim().toLowerCase();
    final showLinux =
        normalizedPlatform.isEmpty ||
        normalizedPlatform == 'linux' ||
        normalizedPlatform == 'other';
    final showMac =
        normalizedPlatform.isEmpty ||
        normalizedPlatform == 'macos' ||
        normalizedPlatform == 'other';

    final isEnabled = widget.wolHint == 'enabled';
    final hasAddress = (widget.serverAddress ?? '').trim().isNotEmpty;
    final Color accent;
    final String pillLabel;
    if (isEnabled) {
      accent = statusColors.success;
      pillLabel = 'Đã bật';
    } else if (hasAddress && !widget.isConnected) {
      accent = scheme.onSurfaceVariant;
      pillLabel = widget.wolHint == 'disabled' ? 'Đang tắt' : 'Chưa kết nối';
    } else if (widget.wolHint == 'disabled') {
      accent = statusColors.warning;
      pillLabel = 'Đang tắt';
    } else {
      accent = statusColors.warning;
      pillLabel = 'Chưa rõ';
    }

    final title = isEnabled
        ? 'Wake-on-LAN trên máy đích'
        : (widget.wolHint == 'disabled'
              ? 'Wake-on-LAN đang tắt trên máy đích'
              : 'Kiểm tra bật Wake-on-LAN trên máy đích');
    final linuxCmd = buildLinuxWolCommand(nicName: widget.nicName);

    final card = Container(
      key: const Key('wol-checklist-card'),
      width: double.infinity,
      padding: EdgeInsets.symmetric(
        horizontal: 10,
        vertical: isEnabled ? 8 : 10,
      ),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: (hasAddress && !widget.isConnected && !isEnabled)
              ? scheme.outlineVariant
              : accent.withValues(alpha: 0.45),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                isEnabled
                    ? Icons.check_circle_outline_rounded
                    : Icons.checklist_rounded,
                size: 15,
                color: accent,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  title,
                  style: textTheme.labelMedium?.copyWith(
                    color: accent,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              AnimatedSwitcher(
                duration: animDuration,
                child: Container(
                  key: ValueKey('wol-pill-$pillLabel'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: accent.withValues(alpha: 0.45)),
                  ),
                  child: Text(
                    pillLabel,
                    style: textTheme.labelSmall?.copyWith(
                      color: accent,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
              if (widget.isConnected && widget.onRefreshStatus != null)
                IconButton(
                  key: const Key('wol-refresh-btn'),
                  tooltip: 'Kiểm tra lại trạng thái Wake-on-LAN',
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.all(4),
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  onPressed: _busy ? null : () => unawaited(_refresh()),
                  icon: _refreshing
                      ? const ThrottledSpinner(size: 13, strokeWidth: 1.8)
                      : Icon(
                          Icons.refresh_rounded,
                          size: 16,
                          color: scheme.onSurfaceVariant,
                        ),
                ),
            ],
          ),
          AnimatedSwitcher(
            duration: animDuration,
            child: _actionError == null
                ? const SizedBox.shrink(key: ValueKey('wol-err-empty'))
                : Padding(
                    key: ValueKey('wol-err-$_actionError'),
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      _actionError!,
                      key: const Key('wol-error'),
                      style: textTheme.bodySmall?.copyWith(color: scheme.error),
                    ),
                  ),
          ),
          if (!isEnabled) ...[
            if (showLinux) ...[
              const SizedBox(height: 8),
              Text(
                widget.isConnected
                    ? 'Linux: bật magic packet trên card mạng và kiểm tra BIOS/UEFI (Wake-on-LAN / PME). Bấm Chạy để mở terminal và tự nhập mật khẩu sudo:'
                    : 'Linux: bật magic packet trên card mạng và kiểm tra BIOS/UEFI (Wake-on-LAN / PME). Kết nối tới máy chủ này để bấm Chạy trực tiếp:',
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 6),
              _buildCommandBox(
                context,
                command: linuxCmd,
                copyButtonKey: const Key('wol-copy-linux-cmd'),
                runButtonKey: const Key('wol-run-linux-cmd'),
              ),
            ],
            if (showMac) ...[
              const SizedBox(height: 8),
              Text(
                widget.isConnected
                    ? 'macOS: chạy lệnh sau trên máy Mac để bật đánh thức qua mạng. Bấm Chạy để mở terminal và tự nhập mật khẩu sudo:'
                    : 'macOS: chạy lệnh sau trên máy Mac để bật đánh thức qua mạng. Kết nối tới máy chủ này để bấm Chạy trực tiếp:',
                style: textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 6),
              _buildCommandBox(
                context,
                command: kMacOsWolCommand,
                copyButtonKey: const Key('wol-copy-macos-cmd'),
                runButtonKey: const Key('wol-run-macos-cmd'),
              ),
            ],
          ],
        ],
      ),
    );

    if (reduceMotion) return card;

    return AnimatedSize(
      duration: animDuration,
      curve: Curves.easeOutCubic,
      alignment: Alignment.topLeft,
      child: card,
    );
  }

  Widget _buildCommandBox(
    BuildContext context, {
    required String command,
    required Key copyButtonKey,
    required Key runButtonKey,
  }) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    final copied = _copiedCommand == command;
    final isRunningThis = _runningCommand == command;
    final hasAddress = (widget.serverAddress ?? '').trim().isNotEmpty;
    final canRun = widget.isConnected && hasAddress && !_busy;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainer,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SelectableText(
            command,
            style: textTheme.bodySmall?.copyWith(
              fontFamily: 'monospace',
              fontSize: 11.5,
              color: scheme.onSurface,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.end,
            children: [
              TextButton.icon(
                key: copyButtonKey,
                onPressed: () => unawaited(_copyCommand(command)),
                icon: Icon(
                  copied ? Icons.check_rounded : Icons.copy_rounded,
                  size: 14,
                ),
                label: Text(
                  copied ? 'Đã sao chép' : 'Sao chép',
                  style: textTheme.labelSmall,
                ),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                ),
              ),
              FilledButton.tonalIcon(
                key: runButtonKey,
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 4,
                  ),
                ),
                onPressed: canRun ? () => unawaited(_runCommand(command)) : null,
                icon: isRunningThis
                    ? const ThrottledSpinner(size: 13, strokeWidth: 1.8)
                    : const Icon(Icons.play_arrow_rounded, size: 16),
                label: Text(
                  isRunningThis ? 'Đang mở terminal…' : 'Chạy',
                  style: textTheme.labelSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
