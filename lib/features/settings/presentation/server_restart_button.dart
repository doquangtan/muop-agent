import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:muop_agent/core/network/server_action.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/connection/data/server_restart.dart';
import 'package:muop_agent/features/connection/domain/connection_repository.dart';

class ServerRestartButton extends StatefulWidget {
  const ServerRestartButton({
    super.key,
    required this.address,
    required this.displayName,
    required this.connection,
    required this.enabled,
    this.restart = restartServer,
    this.header,
  });

  final String address;
  final String displayName;
  final ConnectionRepository connection;
  final bool enabled;
  final Future<ServerActionResult> Function(String) restart;

  /// Nội dung tiêu đề hiển thị cùng hàng với nút (ví dụ trạng thái Socket.IO trong banner).
  final Widget? header;

  @override
  State<ServerRestartButton> createState() => _ServerRestartButtonState();
}

class _ServerRestartButtonState extends State<ServerRestartButton>
    with AutomaticKeepAliveClientMixin {
  bool _confirming = false;
  bool _busy = false;
  String? _message;
  bool _error = false;
  StreamSubscription<bool>? _subscription;

  @override
  bool get wantKeepAlive => _busy;

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  @override
  void didUpdateWidget(ServerRestartButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled) _confirming = false;
  }

  Future<void> _submit() async {
    if (_busy || !widget.enabled || !_confirming) return;
    setState(() {
      _confirming = false;
      _busy = true;
      _message = null;
    });
    updateKeepAlive();
    final connection = widget.connection;
    final address = widget.address;
    // Đăng ký trước POST để không bỏ lỡ lần ngắt và nối lại rất nhanh.
    final reconnected = Completer<void>();
    var disconnected = false;
    _subscription = connection.socketConnectionStream.listen((live) {
      if (!live) disconnected = true;
      if (live && disconnected && !reconnected.isCompleted) {
        reconnected.complete();
      }
    });
    String? failure;
    try {
      final result = await widget.restart(address);
      if (!mounted) return;
      if (!result.ok) failure = result.error;
      if (result.ok || disconnected) {
        await reconnected.future.timeout(const Duration(seconds: 30));
      }
    } on TimeoutException {
      failure = 'Chưa xác nhận được máy chủ đã khởi động lại.';
    } catch (_) {
      failure = 'Không gửi được lệnh khởi động lại máy chủ.';
    } finally {
      await _subscription?.cancel();
      _subscription = null;
    }
    if (!mounted) return;
    try {
      final ping = await connection
          .pingRemoteServer(address)
          .timeout(const Duration(seconds: 6));
      if (!ping.isOnline || !connection.isSocketConnected) {
        failure =
            'Chưa kết nối lại được. Hãy kiểm tra dịch vụ Mướp trên máy chủ.';
      }
    } catch (_) {
      failure = 'Không kiểm tra được kết nối đến máy chủ.';
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = failure != null;
      _message = failure ?? 'Đã kết nối lại với máy chủ.';
    });
    updateKeepAlive();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final duration = reduceMotionOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 180);
    final header = widget.header;
    final button = OutlinedButton.icon(
      style: header == null
          ? null
          : OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            ),
      onPressed: widget.enabled && !_busy
          ? () => setState(() {
              _confirming = true;
              _message = null;
            })
          : null,
      icon: _busy
          ? const ThrottledSpinner(size: 14, strokeWidth: 2)
          : const Icon(Icons.restart_alt_rounded, size: 17),
      label: AnimatedSwitcher(
        duration: duration,
        child: Text(
          _busy ? 'Đang khởi động lại…' : 'Khởi động lại máy chủ',
          key: ValueKey(_busy),
        ),
      ),
    );
    return AnimatedSize(
      duration: duration,
      alignment: Alignment.topLeft,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (header != null)
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                header,
                if (!_confirming) button,
              ],
            ),
          if (_confirming) ...[
            if (header != null) const SizedBox(height: 8),
            Text('Khởi động lại dịch vụ Mướp trên ${widget.displayName}?'),
            const SizedBox(height: 4),
            const Text(
              'Các lượt AI đang chạy có thể bị ngắt. Nếu chạy máy chủ thủ công, bạn cần bật lại bằng tay.',
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              children: [
                TextButton(
                  onPressed: () => setState(() => _confirming = false),
                  child: const Text('Hủy'),
                ),
                FilledButton(
                  onPressed: _submit,
                  child: const Text('Khởi động lại'),
                ),
              ],
            ),
          ] else ...[
            if (header == null)
              Align(alignment: Alignment.centerLeft, child: button),
            if (_message != null)
              Padding(
                padding: EdgeInsets.only(top: header == null ? 4 : 6),
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    _message!,
                    style: TextStyle(
                      color: _error
                          ? Theme.of(context).colorScheme.error
                          : null,
                    ),
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }
}
