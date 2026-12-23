import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/features/desktop/presentation/desktop_policy_section.dart';
import 'package:muop_agent/features/proxy_auth/data/proxy_auth_api.dart';

/// Tab **Proxy & Bảo mật**: CHỈ dành cho máy chủ local hiện tại kết nối lên Reverse Tunnel Proxy
/// và cấp mã 6 số OTP + quản lý thiết bị từ xa đã ghép cặp.
/// (Đăng nhập App từ xa để điều khiển máy local qua Proxy nằm ở tab **Máy chủ**).
/// Chính sách chuột của desktop (Cho phép / Không cho dùng chuột) cũng chỉ chỉnh ở đây, khi kết nối localhost.
class ProxyAccessSection extends StatefulWidget {
  const ProxyAccessSection({
    super.key,
    required this.serverAddress,
    this.api = const ProxyAuthApi(),
    this.proxyStatusStream,
    this.pairingRequestStream,
    this.pairingClearedStream,
  });

  final String serverAddress;
  final ProxyAuthApi api;
  final Stream<dynamic>? proxyStatusStream;
  final Stream<dynamic>? pairingRequestStream;
  final Stream<dynamic>? pairingClearedStream;

  @override
  State<ProxyAccessSection> createState() => _ProxyAccessSectionState();
}

class _ProxyAccessSectionState extends State<ProxyAccessSection>
    with WidgetsBindingObserver {
  final TextEditingController _proxyUrlCtrl = TextEditingController();
  final TextEditingController _localNodeNameCtrl = TextEditingController();

  bool _loading = true;
  bool _busy = false;
  String _busyLabel = '';
  String _errorMessage = '';
  String _statusMessage = '';

  LocalProxyStatusView? _localProxyStatus;
  Map<String, dynamic>? _localPendingNodeLogin;
  LocalOtpPendingView? _localPendingOtp;
  int _localOtpRemainingSecs = 0;
  Timer? _localOtpCountdownTimer;
  List<LocalTrustedDeviceItem> _trustedDevices = const [];

  StreamSubscription<dynamic>? _proxyStatusSub;
  StreamSubscription<dynamic>? _pairingReqSub;
  StreamSubscription<dynamic>? _pairingClearedSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _proxyUrlCtrl.text = defaultPublicProxyUrl;
    if (!kIsWeb) {
      try {
        final host = Platform.localHostname.trim();
        if (host.isNotEmpty) _localNodeNameCtrl.text = host;
      } catch (_) {}
    }
    _bindSocketEvents();
    unawaited(_refreshLocal());
  }

  void _bindSocketEvents() {
    final statusStream =
        widget.proxyStatusStream ?? AppDependencies.socket.on('proxy:status');
    final pairReqStream = widget.pairingRequestStream ??
        AppDependencies.socket.on('local-auth:pairing-request');
    final pairClearStream = widget.pairingClearedStream ??
        AppDependencies.socket.on('local-auth:pairing-cleared');

    _proxyStatusSub = statusStream.listen(_handleProxyStatusEvent);
    _pairingReqSub = pairReqStream.listen((data) {
      if (!mounted || data is! Map) return;
      _setLocalPendingOtp(
        LocalOtpPendingView.fromJson(Map<String, dynamic>.from(data)),
      );
    });
    _pairingClearedSub = pairClearStream.listen((_) {
      if (!mounted) return;
      _setLocalPendingOtp(null);
      unawaited(_refreshLocal());
    });
  }

  void _setLocalPendingOtp(LocalOtpPendingView? otp) {
    _localOtpCountdownTimer?.cancel();
    _localOtpCountdownTimer = null;
    if (!mounted) return;
    setState(() {
      _localPendingOtp = otp;
      _localOtpRemainingSecs = otp?.remainingSecs ?? 0;
    });
    if (otp != null && otp.remainingSecs > 0) {
      _localOtpCountdownTimer = Timer.periodic(
        const Duration(seconds: 1),
        (timer) {
          if (!mounted || _localPendingOtp == null) {
            timer.cancel();
            return;
          }
          if (_localOtpRemainingSecs <= 1) {
            timer.cancel();
            setState(() {
              _localOtpRemainingSecs = 0;
              _localPendingOtp = null;
            });
            unawaited(_refreshLocal());
          } else {
            setState(() => _localOtpRemainingSecs -= 1);
          }
        },
      );
    }
  }

  String _formatCountdown(int secs) {
    final s = secs.clamp(0, 3599);
    final m = s ~/ 60;
    final rem = (s % 60).toString().padLeft(2, '0');
    return '$m:$rem';
  }

  void _handleProxyStatusEvent(dynamic data) {
    if (!mounted || data is! Map) return;
    final map = Map<String, dynamic>.from(data);
    final event = '${map['event'] ?? ''}';
    final error = '${map['error'] ?? ''}'.trim();
    final rawStatus = map['status'];
    final rawPending = map['pendingLogin'];

    setState(() {
      _loading = false;
      if (rawStatus is Map) {
        final parsed = LocalProxyStatusView.fromJson(
          Map<String, dynamic>.from(rawStatus),
        );
        _localProxyStatus = parsed;
        if (parsed.proxyUrl.isNotEmpty) {
          _proxyUrlCtrl.text = parsed.proxyUrl;
        }
      }
      if (rawPending is Map) {
        _localPendingNodeLogin = Map<String, dynamic>.from(rawPending);
      } else if (map.containsKey('pendingLogin')) {
        _localPendingNodeLogin = null;
      }

      switch (event) {
        case 'login_approved':
          _errorMessage = '';
          _statusMessage =
              'Đăng nhập Google + TOTP thành công! Đang kích hoạt Reverse Tunnel…';
        case 'tunnel_connected':
          _errorMessage = '';
          _statusMessage = 'Reverse Tunnel tới Proxy đã kết nối thành công!';
        case 'login_failed':
        case 'login_expired':
          _statusMessage = '';
          _errorMessage = error.isNotEmpty
              ? error
              : 'Đăng nhập gắn máy lên Proxy thất bại.';
        case 'tunnel_disconnected':
          if (error.isNotEmpty) {
            _statusMessage = '';
            _errorMessage = error;
          }
        case 'logout':
          _errorMessage = '';
          _statusMessage =
              'Đã gỡ kết nối Proxy khỏi máy local và xóa toàn bộ thiết bị đã ghép cặp.';
      }
    });

    if (event == 'login_approved' ||
        event == 'tunnel_connected' ||
        event == 'logout') {
      unawaited(_refreshLocal());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _localPendingNodeLogin != null &&
        !_busy) {
      unawaited(_pollLocalNodeAttach());
    }
  }

  @override
  void dispose() {
    _localOtpCountdownTimer?.cancel();
    _proxyStatusSub?.cancel();
    _pairingReqSub?.cancel();
    _pairingClearedSub?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _proxyUrlCtrl.dispose();
    _localNodeNameCtrl.dispose();
    super.dispose();
  }

  Future<void> _runBusy(String label, Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _busyLabel = label;
      _errorMessage = '';
      _statusMessage = '';
    });
    try {
      await action();
    } catch (e) {
      if (mounted) {
        setState(() {
          _errorMessage = e.toString().replaceFirst('Exception: ', '');
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _busyLabel = '';
        });
      }
    }
  }

  /// Đối soát GET trạng thái thật từ máy chủ local.
  Future<void> _refreshLocal() async {
    LocalProxyStatusView? localStatus;
    LocalOtpPendingView? localOtp;
    List<LocalTrustedDeviceItem> devices = const [];
    try {
      localStatus = await widget.api.fetchLocalProxyStatus(widget.serverAddress);
      if (localStatus != null) {
        localOtp = await widget.api.fetchLocalPendingOtp(widget.serverAddress);
        devices = await widget.api.fetchLocalTrustedDevices(widget.serverAddress);
      }
    } catch (_) {}

    if (!mounted) return;
    setState(() {
      _loading = false;
      _localProxyStatus = localStatus;
      if (localStatus != null && localStatus.proxyUrl.isNotEmpty) {
        _proxyUrlCtrl.text = localStatus.proxyUrl;
      }
      _trustedDevices = devices;
    });
    _setLocalPendingOtp(localOtp);
  }

  Future<void> _startLocalNodeAttach() =>
      _runBusy('Đang khởi tạo gắn máy local lên Proxy…', () async {
        final proxyUrl = _proxyUrlCtrl.text.trim();
        if (proxyUrl.isEmpty) {
          throw Exception('Vui lòng nhập địa chỉ Proxy trước');
        }
        final pending = await widget.api.startLocalProxyLogin(
          widget.serverAddress,
          proxyUrl: proxyUrl,
          nodeName: _localNodeNameCtrl.text.trim(),
        );
        if (!mounted) return;
        setState(() {
          _localPendingNodeLogin = pending;
          _statusMessage =
              'Mở trình duyệt đăng nhập Google + nhập TOTP xác nhận gắn máy — hệ thống sẽ tự động kích hoạt tunnel ngay khi xong.';
        });
        final authUrl = Uri.tryParse('${pending['authorizeUrl'] ?? ''}');
        if (authUrl != null) {
          await launchUrl(authUrl, mode: LaunchMode.externalApplication);
        }
      });

  Future<void> _pollLocalNodeAttach() =>
      _runBusy('Đang đối soát xác nhận gắn máy…', () async {
        final done = await widget.api.pollLocalProxyLogin(widget.serverAddress);
        if (!mounted) return;
        setState(() {
          if (done) {
            _localPendingNodeLogin = null;
            _statusMessage =
                'Đã gắn máy local lên Proxy và kích hoạt Reverse Tunnel!';
          } else {
            _statusMessage =
                'Đang chờ bạn hoàn tất xác nhận Google + TOTP trên trình duyệt…';
          }
        });
        await _refreshLocal();
      });

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        DesktopPolicySection(serverAddress: widget.serverAddress),
        const SizedBox(height: 12),
        if (_busy)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Row(
              children: [
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: ThrottledSpinner(strokeWidth: 2),
                ),
                const SizedBox(width: 10),
                Expanded(child: Text(_busyLabel, style: textTheme.bodyMedium)),
              ],
            ),
          ),
        AnimatedSwitcher(
          duration:
              reduceMotion ? Duration.zero : const Duration(milliseconds: 200),
          child: _errorMessage.isNotEmpty
              ? Container(
                  key: const ValueKey('proxy-local-err'),
                  margin: const EdgeInsets.only(bottom: 12),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: scheme.errorContainer,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    _errorMessage,
                    style: textTheme.bodyMedium?.copyWith(
                      color: scheme.onErrorContainer,
                    ),
                  ),
                )
              : _statusMessage.isNotEmpty
                  ? Container(
                      key: const ValueKey('proxy-local-ok'),
                      margin: const EdgeInsets.only(bottom: 12),
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: status.success.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        _statusMessage,
                        style: textTheme.bodyMedium?.copyWith(
                          color: status.success,
                        ),
                      ),
                    )
                  : const SizedBox.shrink(),
        ),
        if (_localPendingOtp != null) ...[
          _buildLocalOtpBanner(context, _localPendingOtp!),
          const SizedBox(height: 16),
        ],
        if (_loading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 28),
            child: Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 16,
                    height: 16,
                    child: ThrottledSpinner(strokeWidth: 2),
                  ),
                  SizedBox(width: 10),
                  Text('Đang tải trạng thái Proxy cục bộ…'),
                ],
              ),
            ),
          )
        else if (_localProxyStatus == null)
          _buildCard(
            context,
            title: 'Quản trị Reverse Tunnel & Cấp mã OTP (chỉ trên máy local)',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Ứng dụng hiện không kết nối trực tiếp vào cổng quản trị cục bộ của máy chủ '
                  '(ví dụ đang điều khiển từ xa qua Proxy). Vì lý do bảo mật, việc gắn máy lên Proxy, '
                  'cấp mã 6 số OTP và thu hồi thiết bị chỉ thực hiện trực tiếp tại máy chủ local (localhost/LAN).',
                  style: textTheme.bodyMedium,
                ),
                const SizedBox(height: 10),
                Text(
                  'Để đăng nhập Proxy từ xa, chọn máy local hoặc nhập mã 6 số OTP, hãy chuyển sang tab "Máy chủ".',
                  style: textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 12),
                OutlinedButton(
                  onPressed: _busy
                      ? null
                      : () => _runBusy('Đang kiểm tra lại…', _refreshLocal),
                  child: const Text('Thử kiểm tra lại'),
                ),
              ],
            ),
          )
        else
          _buildLocalAttachCard(context, scheme, status, textTheme),
      ],
    );
  }

  Widget _buildLocalAttachCard(
    BuildContext context,
    ColorScheme scheme,
    AppStatusColors status,
    TextTheme textTheme,
  ) {
    final local = _localProxyStatus!;
    final pendingAuthUrl = '${_localPendingNodeLogin?['authorizeUrl'] ?? ''}';
    return _buildCard(
      context,
      title: 'Máy chủ local này ↔ Reverse Tunnel Proxy & Cấp OTP',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (local.configured) ...[
            Row(
              children: [
                Icon(
                  Icons.circle,
                  size: 11,
                  color: local.connected ? status.success : status.warning,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Trạng thái tunnel: ${local.connected ? 'Đang kết nối' : 'Chưa kết nối'}',
                    style: textTheme.titleSmall?.copyWith(
                      color: local.connected ? status.success : status.warning,
                    ),
                  ),
                ),
                OutlinedButton(
                  onPressed: _busy
                      ? null
                      : () =>
                          _runBusy('Đang đối soát trạng thái…', _refreshLocal),
                  child: const Text('Làm mới'),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              'Proxy: ${local.proxyUrl} · Máy: ${local.nodeName} (${local.ownerEmail})',
              style: textTheme.bodySmall,
            ),
            if (local.lastError.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                local.lastError,
                style: textTheme.bodySmall?.copyWith(color: scheme.error),
              ),
            ],
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.tonal(
                  onPressed: _busy
                      ? null
                      : () => _runBusy(
                            local.enabled
                                ? 'Đang tạm tắt tunnel…'
                                : 'Đang bật lại tunnel…',
                            () async {
                              await widget.api.toggleLocalProxy(
                                widget.serverAddress,
                                enabled: !local.enabled,
                              );
                              await _refreshLocal();
                            },
                          ),
                  child: Text(
                    local.enabled ? 'Tạm tắt tunnel' : 'Bật lại tunnel',
                  ),
                ),
                OutlinedButton(
                  onPressed: _busy
                      ? null
                      : () => _runBusy('Đang ngắt Proxy…', () async {
                            await widget.api
                                .logoutLocalProxy(widget.serverAddress);
                            await _refreshLocal();
                          }),
                  child: const Text('Gỡ kết nối Proxy khỏi máy local'),
                ),
              ],
            ),
          ] else ...[
            Text(
              'Đăng nhập Google + TOTP trực tiếp ngay tại đây để gắn máy chủ local này lên Proxy công cộng (không cần dùng CLI).',
              style: textTheme.bodySmall,
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _proxyUrlCtrl,
              enabled: !_busy,
              decoration: const InputDecoration(
                labelText: 'Địa chỉ Proxy công cộng (HTTPS)',
                hintText: defaultPublicProxyUrl,
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _localNodeNameCtrl,
              enabled: !_busy,
              decoration: const InputDecoration(
                labelText: 'Tên gợi nhớ cho máy local này (ví dụ pc-nha)',
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: _busy ? null : _startLocalNodeAttach,
                  icon: const Icon(Icons.cloud_upload_outlined, size: 18),
                  label: Text(
                    _localPendingNodeLogin == null
                        ? 'Đăng nhập Google để gắn máy này'
                        : 'Tạo lại phiên đăng nhập',
                  ),
                ),
                if (_localPendingNodeLogin != null)
                  FilledButton.tonalIcon(
                    onPressed: _busy ? null : _pollLocalNodeAttach,
                    icon: const Icon(Icons.check_circle_outline, size: 18),
                    label: const Text('Đã xác nhận — Kích hoạt Tunnel'),
                  ),
              ],
            ),
            if (_localPendingNodeLogin != null) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SelectableText(
                      'Mã xác nhận máy: ${_localPendingNodeLogin!['userCode'] ?? ''}',
                      style: textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '1. Hoàn tất đăng nhập Google & nhập mã TOTP 6 số trên trình duyệt vừa mở.\n'
                      '2. Quay lại cửa sổ này — tunnel sẽ tự kích hoạt ngay sau khi xác nhận.',
                      style: textTheme.bodySmall,
                    ),
                    if (pendingAuthUrl.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          OutlinedButton.icon(
                            onPressed: () {
                              final u = Uri.tryParse(pendingAuthUrl);
                              if (u != null) {
                                launchUrl(
                                  u,
                                  mode: LaunchMode.externalApplication,
                                );
                              }
                            },
                            icon: const Icon(Icons.open_in_new, size: 16),
                            label: const Text('Mở lại trình duyệt'),
                          ),
                          OutlinedButton.icon(
                            onPressed: () {
                              Clipboard.setData(
                                ClipboardData(text: pendingAuthUrl),
                              );
                              setState(() {
                                _statusMessage =
                                    'Đã sao chép đường dẫn đăng nhập Google.';
                              });
                            },
                            icon: const Icon(Icons.copy_rounded, size: 16),
                            label: const Text('Sao chép link'),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ],
          const Divider(height: 24),
          Row(
            children: [
              Expanded(
                child: Text(
                  'Thiết bị từ xa đã ghép cặp (${_trustedDevices.length})',
                  style: textTheme.titleSmall,
                ),
              ),
              OutlinedButton(
                onPressed: _busy
                    ? null
                    : () => _runBusy('Đang xoay khóa máy chủ…', () async {
                          await widget.api
                              .rotateLocalServerKey(widget.serverAddress);
                          await _refreshLocal();
                        }),
                child: const Text('Xoay khóa server_key'),
              ),
            ],
          ),
          const SizedBox(height: 6),
          if (_trustedDevices.isEmpty)
            Text(
              'Chưa có thiết bị từ xa nào được phép điều khiển máy này. '
              'Khi App Native từ xa yêu cầu ghép cặp, mã 6 số OTP sẽ tự động hiện tại đây.',
              style: textTheme.bodySmall,
            )
          else
            for (final d in _trustedDevices)
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('${d.name} (${d.platform})'),
                subtitle: Text(d.email),
                trailing: TextButton(
                  onPressed: _busy
                      ? null
                      : () => _runBusy('Đang thu hồi thiết bị…', () async {
                            await widget.api.revokeLocalTrustedDevice(
                              widget.serverAddress,
                              d.deviceId,
                            );
                            await _refreshLocal();
                          }),
                  child: const Text('Thu hồi'),
                ),
              ),
        ],
      ),
    );
  }

  Widget _buildLocalOtpBanner(BuildContext context, LocalOtpPendingView otp) {
    final scheme = context.scheme;
    final textTheme = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.primaryContainer,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.primary),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Yêu cầu ghép cặp thiết bị từ xa (Cấp mã 6 số OTP)',
            style: textTheme.titleSmall?.copyWith(
              color: scheme.onPrimaryContainer,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            'Thiết bị: ${otp.deviceName} (${otp.platform}) · ${otp.email} · IP ${otp.actorIp}'
            '${_localOtpRemainingSecs > 0 ? ' · Còn ${_formatCountdown(_localOtpRemainingSecs)}' : ''}',
            style:
                textTheme.bodySmall?.copyWith(color: scheme.onPrimaryContainer),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              SelectableText(
                otp.otpCode,
                style: textTheme.headlineMedium?.copyWith(
                  letterSpacing: 6,
                  fontWeight: FontWeight.w800,
                  color: scheme.onPrimaryContainer,
                ),
              ),
              const SizedBox(width: 12),
              IconButton(
                tooltip: 'Sao chép mã 6 số',
                onPressed: () =>
                    Clipboard.setData(ClipboardData(text: otp.otpCode)),
                icon: const Icon(Icons.copy_rounded, size: 18),
              ),
              const Spacer(),
              FilledButton.tonal(
                onPressed: _busy
                    ? null
                    : () => _runBusy('Đang từ chối…', () async {
                          await widget.api
                              .rejectLocalPendingOtp(widget.serverAddress);
                          await _refreshLocal();
                        }),
                child: const Text('Từ chối ngay'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildCard(
    BuildContext context, {
    required String title,
    required Widget child,
  }) {
    final scheme = context.scheme;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: Theme.of(context)
                .textTheme
                .titleMedium
                ?.copyWith(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 12),
          child,
        ],
      ),
    );
  }
}
