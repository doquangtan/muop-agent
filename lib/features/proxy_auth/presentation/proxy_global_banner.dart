import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/network/proxy_auth_session.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/proxy_auth/data/proxy_auth_api.dart';

/// Thanh thông báo bảo mật toàn ứng dụng (gắn tại chỗ ở đỉnh Dashboard, KHÔNG dùng hộp thoại tự bật):
/// 1. Trên máy local: tự hiện mã 6 số OTP ngay khi có thiết bị từ xa yêu cầu ghép cặp (`local-auth:pairing-request`).
/// 2. Trên máy từ xa qua Proxy: hiện cảnh báo + nút 1 chạm mở "Proxy & Bảo mật" khi cần ghép cặp OTP hoặc đăng nhập lại.
class ProxyGlobalBanner extends StatefulWidget {
  const ProxyGlobalBanner({
    super.key,
    required this.serverAddress,
    required this.onOpenProxySettings,
    this.api = const ProxyAuthApi(),
    this.pairingRequestStream,
    this.pairingClearedStream,
    this.authEventsStream,
    this.devicesUpdatedStream,
  });

  final String serverAddress;
  final VoidCallback onOpenProxySettings;
  final ProxyAuthApi api;
  final Stream<dynamic>? pairingRequestStream;
  final Stream<dynamic>? pairingClearedStream;
  final Stream<ProxyAuthEvent>? authEventsStream;
  /// Sự kiện `local-auth:devices-updated` của máy chủ local (thu hồi thiết bị -> cần ghép cặp lại)
  final Stream<dynamic>? devicesUpdatedStream;

  @override
  State<ProxyGlobalBanner> createState() => _ProxyGlobalBannerState();
}

class _ProxyGlobalBannerState extends State<ProxyGlobalBanner> {
  LocalOtpPendingView? _pendingOtp;
  int _remainingSecs = 0;
  Timer? _countdownTimer;
  ProxyAuthEvent? _authEvent;
  bool _rejecting = false;

  StreamSubscription<dynamic>? _pairReqSub;
  StreamSubscription<dynamic>? _pairClearSub;
  StreamSubscription<ProxyAuthEvent>? _authSub;
  StreamSubscription<dynamic>? _devicesSub;

  @override
  void initState() {
    super.initState();
    _subscribe();
    unawaited(_loadInitialPendingOtp());
  }

  @override
  void didUpdateWidget(covariant ProxyGlobalBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.serverAddress != widget.serverAddress) {
      _setPendingOtp(null);
      setState(() {
        _authEvent = null;
      });
      unawaited(_loadInitialPendingOtp());
    }
  }

  void _setPendingOtp(LocalOtpPendingView? otp) {
    _countdownTimer?.cancel();
    _countdownTimer = null;
    if (!mounted) return;
    setState(() {
      _pendingOtp = otp;
      _remainingSecs = otp?.remainingSecs ?? 0;
    });
    if (otp != null && otp.remainingSecs > 0) {
      _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (!mounted || _pendingOtp == null) {
          timer.cancel();
          return;
        }
        if (_remainingSecs <= 1) {
          timer.cancel();
          setState(() {
            _remainingSecs = 0;
            _pendingOtp = null;
          });
          unawaited(_loadInitialPendingOtp());
        } else {
          setState(() => _remainingSecs -= 1);
        }
      });
    }
  }

  String _formatCountdown(int secs) {
    final s = secs.clamp(0, 3599);
    final m = s ~/ 60;
    final rem = (s % 60).toString().padLeft(2, '0');
    return '$m:$rem';
  }

  void _subscribe() {
    final reqStream = widget.pairingRequestStream ??
        AppDependencies.socket.on('local-auth:pairing-request');
    final clearStream = widget.pairingClearedStream ??
        AppDependencies.socket.on('local-auth:pairing-cleared');
    final authStream =
        widget.authEventsStream ?? ProxyAuthSession.instance.events;

    _pairReqSub = reqStream.listen((data) {
      if (!mounted || data is! Map) return;
      _setPendingOtp(
        LocalOtpPendingView.fromJson(Map<String, dynamic>.from(data)),
      );
    });
    _pairClearSub = clearStream.listen((_) {
      if (!mounted) return;
      _setPendingOtp(null);
    });
    _authSub = authStream.listen((ev) {
      if (!mounted) return;
      setState(() => _authEvent = ev);
    });
    final devicesStream = widget.devicesUpdatedStream ??
        AppDependencies.socket.on('local-auth:devices-updated');
    _devicesSub = devicesStream.listen((data) {
      if (data is! Map) return;
      unawaited(
        ProxyAuthSession.instance.handleDeviceRevoked(
          Map<String, dynamic>.from(data),
        ),
      );
    });
  }

  Future<void> _loadInitialPendingOtp() async {
    try {
      final otp = await widget.api.fetchLocalPendingOtp(widget.serverAddress);
      if (mounted && otp != null) {
        _setPendingOtp(otp);
      }
    } catch (_) {}
  }

  Future<void> _rejectOtp() async {
    if (_rejecting) return;
    setState(() => _rejecting = true);
    try {
      await widget.api.rejectLocalPendingOtp(widget.serverAddress);
      final latest = await widget.api.fetchLocalPendingOtp(widget.serverAddress);
      if (mounted) _setPendingOtp(latest);
    } finally {
      if (mounted) setState(() => _rejecting = false);
    }
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    _pairReqSub?.cancel();
    _pairClearSub?.cancel();
    _authSub?.cancel();
    _devicesSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final dur = reduceMotion ? Duration.zero : const Duration(milliseconds: 220);

    Widget content = const SizedBox.shrink();
    if (_pendingOtp != null) {
      content = _buildOtpBar(context, _pendingOtp!);
    } else if (_authEvent != null) {
      content = _buildAuthBar(context, _authEvent!);
    }

    return AnimatedSize(
      duration: dur,
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: AnimatedSwitcher(
        duration: dur,
        child: content,
      ),
    );
  }

  Widget _buildOtpBar(BuildContext context, LocalOtpPendingView otp) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    return Material(
      key: ValueKey('global-otp-${otp.challengeId}'),
      color: scheme.primaryContainer,
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            children: [
              Icon(Icons.verified_user_outlined, color: scheme.onPrimaryContainer),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'Mã ghép cặp 6 số cho thiết bị "${otp.deviceName}" (${otp.platform}) · IP ${otp.actorIp}',
                      style: textTheme.labelLarge?.copyWith(
                        color: scheme.onPrimaryContainer,
                        fontWeight: FontWeight.w600,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      '${otp.email}${_remainingSecs > 0 ? ' · Còn ${_formatCountdown(_remainingSecs)}' : ''}',
                      style: textTheme.bodySmall?.copyWith(
                        color: scheme.onPrimaryContainer.withValues(alpha: 0.85),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              SelectableText(
                otp.otpCode,
                style: textTheme.titleLarge?.copyWith(
                  letterSpacing: 5,
                  fontWeight: FontWeight.w800,
                  color: scheme.onPrimaryContainer,
                ),
              ),
              IconButton(
                tooltip: 'Sao chép mã 6 số',
                onPressed: () =>
                    Clipboard.setData(ClipboardData(text: otp.otpCode)),
                icon: Icon(
                  Icons.copy_rounded,
                  size: 18,
                  color: scheme.onPrimaryContainer,
                ),
              ),
              const SizedBox(width: 4),
              if (_rejecting)
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: ThrottledSpinner(strokeWidth: 2),
                )
              else
                FilledButton.tonal(
                  onPressed: _rejectOtp,
                  child: const Text('Từ chối ngay'),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildAuthBar(BuildContext context, ProxyAuthEvent ev) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    return Material(
      key: ValueKey('global-auth-${ev.code}-${ev.nodeId}'),
      color: scheme.errorContainer,
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          child: Row(
            children: [
              Icon(Icons.lock_outline_rounded, color: scheme.onErrorContainer),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  ev.message,
                  style: textTheme.bodyMedium?.copyWith(
                    color: scheme.onErrorContainer,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonal(
                onPressed: () {
                  setState(() => _authEvent = null);
                  widget.onOpenProxySettings();
                },
                child: const Text('Mở cài đặt Máy chủ'),
              ),
              IconButton(
                tooltip: 'Đóng thông báo',
                onPressed: () => setState(() => _authEvent = null),
                icon: Icon(
                  Icons.close_rounded,
                  size: 18,
                  color: scheme.onErrorContainer,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
