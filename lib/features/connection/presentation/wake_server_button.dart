import 'dart:async';

import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/connection/domain/connection_repository.dart';
import 'package:muop_agent/features/connection/domain/saved_servers.dart';

/// Thời gian chờ máy thức dậy qua sự kiện socket reconnect trước khi báo lỗi.
const Duration kWakeWaitTimeout = Duration(seconds: 90);

/// Lệnh bật Wake-on-LAN gợi ý cho Linux (không tự thực thi).
const String kLinuxWolCommand =
    'nmcli connection modify <kết nối> 802-3-ethernet.wake-on-lan magic';

/// Lệnh bật Wake-on-LAN gợi ý cho macOS (không tự thực thi).
const String kMacOsWolCommand = 'sudo pmset -a womp 1';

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

/// Danh sách kiểm bật Wake-on-LAN trên máy đích khi `wolHint` là `disabled` hoặc `unknown`.
/// Chỉ hiển thị hướng dẫn và nút sao chép lệnh; tuyệt đối không tự chạy `sudo`.
class WolChecklistCard extends StatefulWidget {
  const WolChecklistCard({
    super.key,
    required this.wolHint,
    this.platform,
  });

  final String wolHint;

  /// `'linux'` | `'macos'` | null (hiện cả hai nếu chưa rõ hệ điều hành)
  final String? platform;

  @override
  State<WolChecklistCard> createState() => _WolChecklistCardState();
}

class _WolChecklistCardState extends State<WolChecklistCard> {
  String? _copiedCommand;
  Timer? _copiedResetTimer;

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

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final warning = context.status.warning;
    final textTheme = Theme.of(context).textTheme;
    final normalizedPlatform = (widget.platform ?? '').trim().toLowerCase();
    final showLinux =
        normalizedPlatform.isEmpty ||
        normalizedPlatform == 'linux' ||
        normalizedPlatform == 'other';
    final showMac =
        normalizedPlatform.isEmpty ||
        normalizedPlatform == 'macos' ||
        normalizedPlatform == 'other';

    final title = widget.wolHint == 'disabled'
        ? 'Wake-on-LAN đang tắt trên máy đích'
        : 'Kiểm tra bật Wake-on-LAN trên máy đích';

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: warning.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.checklist_rounded, size: 15, color: warning),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  title,
                  style: textTheme.labelMedium?.copyWith(
                    color: warning,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          if (showLinux) ...[
            const SizedBox(height: 8),
            Text(
              'Linux: bật magic packet trên card mạng và kiểm tra BIOS/UEFI (Wake-on-LAN / PME):',
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 4),
            _buildCommandBox(
              context,
              command: kLinuxWolCommand,
              copyButtonKey: const Key('wol-copy-linux-cmd'),
            ),
          ],
          if (showMac) ...[
            const SizedBox(height: 8),
            Text(
              'macOS: chạy lệnh sau trong Terminal trên máy Mac để bật đánh thức qua mạng:',
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 4),
            _buildCommandBox(
              context,
              command: kMacOsWolCommand,
              copyButtonKey: const Key('wol-copy-macos-cmd'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildCommandBox(
    BuildContext context, {
    required String command,
    required Key copyButtonKey,
  }) {
    final scheme = context.scheme;
    final copied = _copiedCommand == command;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: scheme.surfaceContainer,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Row(
        children: [
          Expanded(
            child: SelectableText(
              command,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                fontFamily: 'monospace',
                color: scheme.onSurface,
              ),
            ),
          ),
          const SizedBox(width: 6),
          TextButton.icon(
            key: copyButtonKey,
            onPressed: () => unawaited(_copyCommand(command)),
            icon: Icon(
              copied ? Icons.check_rounded : Icons.copy_rounded,
              size: 14,
            ),
            label: Text(copied ? 'Đã sao chép' : 'Sao chép'),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            ),
          ),
        ],
      ),
    );
  }
}
