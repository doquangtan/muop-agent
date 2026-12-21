import 'dart:async';
import 'dart:io' show HttpServer, InternetAddress, Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/proxy_auth_session.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/core/widgets/throttled_spinner.dart';
import 'package:muop_agent/core/widgets/throttled_ticker.dart';
import 'package:muop_agent/features/proxy_auth/data/proxy_auth_api.dart';

/// Kết quả trả về từ hộp thoại đăng nhập Google / ghép cặp OTP local.
class ProxyDialogConnectResult {
  const ProxyDialogConnectResult({
    required this.proxyUrl,
    required this.accountKey,
    required this.nodeId,
    required this.nodeName,
    required this.email,
  });

  final String proxyUrl;
  final String accountKey;
  final String nodeId;
  final String nodeName;
  final String email;
}

/// Mở popup Dialog đăng nhập bằng Google (OAuth + Proxy TOTP) và nhập mã 6 số OTP từ máy chủ local.
/// - Khi [addAccount] = `true`: luôn mở thẳng bước đăng nhập Google để thêm tài khoản mới (không ghi đè các tài khoản cũ).
/// - Khi [initialPairNode] khác null: mở thẳng bước nhập mã 6 số OTP cho máy local thuộc [initialAccountKey].
Future<ProxyDialogConnectResult?> showProxyGoogleLoginDialog(
  BuildContext context, {
  String initialProxyUrl = defaultPublicProxyUrl,
  String? initialAccountKey,
  ProxyNodeItem? initialPairNode,
  bool addAccount = false,
  ProxyAuthApi api = const ProxyAuthApi(),
}) {
  return showDialog<ProxyDialogConnectResult>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => _ProxyGoogleLoginDialog(
      initialProxyUrl: initialProxyUrl,
      initialAccountKey: initialAccountKey,
      initialPairNode: initialPairNode,
      addAccount: addAccount,
      api: api,
    ),
  );
}

class _ProxyGoogleLoginDialog extends StatefulWidget {
  const _ProxyGoogleLoginDialog({
    required this.initialProxyUrl,
    this.initialAccountKey,
    this.initialPairNode,
    this.addAccount = false,
    required this.api,
  });

  final String initialProxyUrl;
  final String? initialAccountKey;
  final ProxyNodeItem? initialPairNode;
  final bool addAccount;
  final ProxyAuthApi api;

  @override
  State<_ProxyGoogleLoginDialog> createState() =>
      _ProxyGoogleLoginDialogState();
}

class _ProxyGoogleLoginDialogState extends State<_ProxyGoogleLoginDialog> {
  final TextEditingController _proxyUrlCtrl = TextEditingController();
  final TextEditingController _mfaTokenCtrl = TextEditingController();
  final TextEditingController _totpCtrl = TextEditingController();
  final TextEditingController _localOtpCtrl = TextEditingController();

  bool _loadingInitial = true;
  bool _busy = false;
  String _busyLabel = '';
  String _errorMessage = '';
  String _statusMessage = '';
  bool _showCustomProxyField = false;

  GoogleStartResult? _pendingGoogle;
  HttpServer? _oauthCallbackServer;
  Timer? _oauthCallbackTimeout;
  String _pendingTotpSecret = '';
  bool _isTotpEnrollMode = false;
  List<String> _recoveryCodes = const [];

  ProxySessionRecord? _session;
  List<ProxyNodeItem> _nodes = const [];

  // Bước nhập 6 số OTP từ máy chủ local
  ProxyNodeItem? _pairingNode;
  String _pairingChallengeId = '';

  @override
  void initState() {
    super.initState();
    _proxyUrlCtrl.text = widget.initialProxyUrl.startsWith('https://')
        ? widget.initialProxyUrl
        : defaultPublicProxyUrl;
    unawaited(_initLoad());
  }

  @override
  void dispose() {
    _closeOAuthCallbackServer();
    _proxyUrlCtrl.dispose();
    _mfaTokenCtrl.dispose();
    _totpCtrl.dispose();
    _localOtpCtrl.dispose();
    super.dispose();
  }

  String get _effectiveProxyUrl => _proxyUrlCtrl.text.trim().isNotEmpty
      ? normalizeBaseUrl(_proxyUrlCtrl.text)
      : defaultPublicProxyUrl;

  Future<void> _initLoad() async {
    if (widget.addAccount && widget.initialPairNode == null) {
      if (mounted) {
        setState(() {
          _loadingInitial = false;
          _session = null;
          _nodes = const [];
        });
      }
      return;
    }
    final sess = await ProxyAuthSession.instance.sessionForAddress(
      _effectiveProxyUrl,
      accountKey: widget.initialAccountKey,
    );
    List<ProxyNodeItem> nodes = const [];
    ProxySessionRecord? latest = sess;
    if (sess != null) {
      try {
        latest = await widget.api.refreshMe(
              sess.proxyBaseUrl,
              accountKey: sess.accountKey,
            ) ??
            sess;
        nodes = await widget.api.fetchMyNodes(
          sess.proxyBaseUrl,
          accountKey: sess.accountKey,
        );
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() {
      _loadingInitial = false;
      _session = latest;
      _nodes = nodes;
    });
    if (latest != null && widget.initialPairNode != null) {
      await _startLocalOtpPairing(widget.initialPairNode!);
    }
  }

  void _closeOAuthCallbackServer() {
    _oauthCallbackTimeout?.cancel();
    _oauthCallbackTimeout = null;
    final srv = _oauthCallbackServer;
    _oauthCallbackServer = null;
    if (srv != null) {
      unawaited(srv.close(force: true));
    }
  }

  Future<String> _startLoopbackOAuthServer() async {
    _closeOAuthCallbackServer();
    if (kIsWeb ||
        !(Platform.isLinux || Platform.isMacOS || Platform.isWindows)) {
      return '';
    }
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _oauthCallbackServer = server;
      _oauthCallbackTimeout = Timer(const Duration(minutes: 5), () {
        _closeOAuthCallbackServer();
      });
      unawaited(() async {
        try {
          await for (final req in server) {
            if (req.uri.path == '/callback') {
              final q = req.uri.queryParameters;
              final mfa = (q['mfa_challenge'] ?? '').trim();
              final needsEnroll = q['needs_totp_enroll'] == '1';
              final totpSecret = (q['totp_secret'] ?? '').trim();
              final totpQr = (q['totp_qr'] ?? '').trim();
              final qrHtml = needsEnroll &&
                      totpQr.startsWith('data:image/svg+xml;base64,')
                  ? '<div style="margin:18px auto;background:#fff;padding:12px;border-radius:12px;display:inline-block">'
                      '<img src="$totpQr" width="204" height="204" alt="QR TOTP" />'
                      '</div>'
                      '<p style="font-size:13px;color:#9aa3b2">Quét mã QR bằng <b>Google Authenticator / Authy</b> rồi quay lại ứng dụng Mướp Agent nhập mã 6 số.</p>'
                  : '<p style="color:#9aa3b2">Bạn có thể đóng tab này và quay lại ứng dụng <b>Mướp Agent</b> để nhập mã TOTP 6 số.</p>';
              req.response.statusCode = 200;
              req.response.headers
                  .set('content-type', 'text/html; charset=utf-8');
              req.response.write(
                '<!doctype html><html lang="vi"><body style="margin:0;min-height:100vh;background:#111318;color:#eef1f7;font-family:-apple-system,BlinkMacSystemFont,Segoe UI,Roboto,sans-serif;display:flex;align-items:center;justify-content:center;padding:24px">'
                '<div style="max-width:460px;background:#181b22;border:1px solid rgba(255,255,255,0.12);border-radius:16px;padding:24px;text-align:center">'
                '<h2 style="margin:0 0 10px">Đã nhận xác thực Google!</h2>'
                '$qrHtml'
                '</div></body></html>',
              );
              await req.response.close();
              if (mounted && mfa.isNotEmpty) {
                setState(() {
                  _mfaTokenCtrl.text = mfa;
                  _isTotpEnrollMode = needsEnroll;
                  _pendingTotpSecret = totpSecret;
                  _errorMessage = '';
                  _statusMessage = needsEnroll
                      ? 'Đã nhận mã xác thực Google tự động! Thêm khóa TOTP vào Authenticator rồi nhập 6 số.'
                      : 'Đã nhận mã xác thực Google tự động! Nhập mã TOTP 6 số để tiếp tục.';
                });
              }
              _closeOAuthCallbackServer();
              break;
            }
            req.response.statusCode = 404;
            await req.response.close();
          }
        } catch (_) {}
      }());
      return 'http://127.0.0.1:${server.port}/callback';
    } catch (_) {
      return '';
    }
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

  Future<void> _startGoogleLogin() =>
      _runBusy('Đang khởi tạo đăng nhập Google…', () async {
        final redirectScheme = await _startLoopbackOAuthServer();
        final started = await widget.api.startGoogleLogin(
          _effectiveProxyUrl,
          redirectScheme: redirectScheme,
        );
        if (!mounted) return;
        setState(() {
          _pendingGoogle = started;
          _pendingTotpSecret = '';
          _statusMessage = redirectScheme.isNotEmpty
              ? 'Đã mở trình duyệt đăng nhập Google. Sau khi xác thực, trình duyệt sẽ tự gửi mã về hộp thoại này.'
              : 'Đã mở trình duyệt đăng nhập Google. Sau khi xác thực, dán mã thử thách bên dưới.';
        });
        final authUri = Uri.tryParse(started.authorizeUrl);
        if (authUri != null) {
          await launchUrl(authUri, mode: LaunchMode.externalApplication);
        }
      });

  Future<void> _submitTotp() => _runBusy('Đang xác thực Proxy TOTP…', () async {
        final pending = _pendingGoogle;
        if (pending == null) {
          throw Exception('Cần bấm "Đăng nhập bằng Google" trước');
        }
        final res = await widget.api.completeTotp(
          _effectiveProxyUrl,
          mfaChallengeToken: _mfaTokenCtrl.text,
          codeVerifier: pending.codeVerifier,
          totpCode: _totpCtrl.text,
          isEnroll: _isTotpEnrollMode,
        );
        _closeOAuthCallbackServer();
        if (!mounted) return;
        setState(() {
          _pendingGoogle = null;
          _pendingTotpSecret = '';
          _mfaTokenCtrl.clear();
          _totpCtrl.clear();
          _session = res.session;
          _nodes = res.nodes;
          _recoveryCodes = res.recoveryCodes;
          _statusMessage = 'Đăng nhập Google thành công!';
        });
        // Nếu chỉ có 1 máy local online chưa ghép cặp -> tự yêu cầu mã 6 số OTP luôn để nhập ngay trên dialog
        final onlineUnpaired = res.nodes
            .where(
              (n) =>
                  n.online &&
                  !res.session.edgeTokensByNode.containsKey(n.nodeId),
            )
            .toList();
        if (res.recoveryCodes.isEmpty && onlineUnpaired.length == 1) {
          final target = onlineUnpaired.first;
          setState(() {
            _busyLabel = 'Đang gửi yêu cầu mã 6 số OTP tới ${target.name}…';
          });
          await _requestLocalOtpChallengeInner(target);
        }
      });

  Future<void> _requestLocalOtpChallengeInner(ProxyNodeItem node) async {
    final accountKey = _session?.accountKey ?? widget.initialAccountKey;
    final chId = await widget.api.requestLocalOtpChallenge(
      _effectiveProxyUrl,
      node.nodeId,
      accountKey: accountKey,
    );
    if (!mounted) return;
    setState(() {
      _pairingNode = node;
      _pairingChallengeId = chId;
      _localOtpCtrl.clear();
      _statusMessage =
          'Mã 6 số đang hiển thị trên máy "${node.name}" (app local, thông báo desktop hoặc menu System Tray).';
    });
  }

  Future<void> _startLocalOtpPairing(ProxyNodeItem node) => _runBusy(
        'Đang gửi yêu cầu mã 6 số OTP tới ${node.name}…',
        () => _requestLocalOtpChallengeInner(node),
      );

  Future<void> _verifyLocalOtp() =>
      _runBusy('Đang xác nhận mã 6 số OTP…', () async {
        final node = _pairingNode;
        final session = _session;
        if (node == null || session == null) return;
        final edge = await widget.api.verifyLocalOtp(
          _effectiveProxyUrl,
          node.nodeId,
          challengeId: _pairingChallengeId,
          otpCode: _localOtpCtrl.text,
          accountKey: session.accountKey,
        );
        await ProxyAuthSession.instance.saveEdgeToken(
          _effectiveProxyUrl,
          node.nodeId,
          edge,
          nodeName: node.name,
          accountKey: session.accountKey,
        );
        if (!mounted) return;
        Navigator.of(context).pop(
          ProxyDialogConnectResult(
            proxyUrl: _effectiveProxyUrl,
            accountKey: session.accountKey,
            nodeId: node.nodeId,
            nodeName: node.name,
            email: session.email,
          ),
        );
      });

  Future<void> _connectNode(ProxyNodeItem node) async {
    final session = _session;
    if (session == null) return;
    if (!session.edgeTokensByNode.containsKey(node.nodeId)) {
      await _startLocalOtpPairing(node);
      return;
    }
    await ProxyAuthSession.instance.selectNode(
      _effectiveProxyUrl,
      node.nodeId,
      nodeName: node.name,
      accountKey: session.accountKey,
      activateAccount: true,
    );
    if (!mounted) return;
    Navigator.of(context).pop(
      ProxyDialogConnectResult(
        proxyUrl: _effectiveProxyUrl,
        accountKey: session.accountKey,
        nodeId: node.nodeId,
        nodeName: node.name,
        email: session.email,
      ),
    );
  }

  Future<void> _refreshNodes() => _runBusy('Đang tải danh sách máy chủ…', () async {
        final sess = _session;
        if (sess == null) return;
        final latest = await widget.api.refreshMe(
              sess.proxyBaseUrl,
              accountKey: sess.accountKey,
            ) ??
            sess;
        final nodes = await widget.api.fetchMyNodes(
          sess.proxyBaseUrl,
          accountKey: sess.accountKey,
        );
        if (!mounted) return;
        setState(() {
          _session = latest;
          _nodes = nodes;
        });
      });

  Future<void> _logout() => _runBusy('Đang đăng xuất…', () async {
        final sess = _session;
        if (sess != null) {
          await widget.api.logoutProxy(
            sess.proxyBaseUrl,
            accountKey: sess.accountKey,
          );
        }
        if (!mounted) return;
        setState(() {
          _session = null;
          _nodes = const [];
          _pairingNode = null;
          _pairingChallengeId = '';
          _recoveryCodes = const [];
          _statusMessage = 'Đã đăng xuất khỏi tài khoản Google.';
        });
      });

  @override
  Widget build(BuildContext context) {
    final scheme = context.scheme;
    final status = context.status;
    final textTheme = Theme.of(context).textTheme;
    final reduceMotion = reduceMotionOf(context);

    final title = _pairingNode != null
        ? 'Nhập mã 6 số OTP từ máy local'
        : _session != null
            ? 'Tài khoản Google · Chọn máy local'
            : _pendingGoogle != null
                ? 'Xác thực Proxy TOTP'
                : 'Đăng nhập bằng Google';

    return AlertDialog(
      title: Row(
        children: [
          Icon(
            _pairingNode != null
                ? Icons.pin_outlined
                : Icons.account_circle_outlined,
            size: 22,
            color: scheme.primary,
          ),
          const SizedBox(width: 10),
          Expanded(child: Text(title, style: textTheme.titleMedium)),
        ],
      ),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_busy)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Row(
                    children: [
                      const SizedBox(
                        width: 16,
                        height: 16,
                        child: ThrottledSpinner(strokeWidth: 2),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(_busyLabel, style: textTheme.bodySmall),
                      ),
                    ],
                  ),
                ),
              AnimatedSwitcher(
                duration: reduceMotion
                    ? Duration.zero
                    : const Duration(milliseconds: 180),
                child: _errorMessage.isNotEmpty
                    ? Container(
                        key: const ValueKey('dlg-err'),
                        margin: const EdgeInsets.only(bottom: 12),
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: scheme.errorContainer,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          _errorMessage,
                          style: textTheme.bodySmall?.copyWith(
                            color: scheme.onErrorContainer,
                          ),
                        ),
                      )
                    : _statusMessage.isNotEmpty
                        ? Container(
                            key: const ValueKey('dlg-ok'),
                            margin: const EdgeInsets.only(bottom: 12),
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: status.success.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              _statusMessage,
                              style: textTheme.bodySmall?.copyWith(
                                color: status.success,
                              ),
                            ),
                          )
                        : const SizedBox.shrink(),
              ),
              if (_loadingInitial)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 20),
                  child: Center(child: ThrottledSpinner(strokeWidth: 2)),
                )
              else if (_pairingNode != null)
                _buildLocalOtpStep(context, scheme, textTheme)
              else if (_session != null)
                _buildNodesStep(context, scheme, status, textTheme)
              else
                _buildGoogleAndTotpStep(context, scheme, textTheme),
            ],
          ),
        ),
      ),
      actions: [
        if (_pairingNode != null && widget.initialPairNode == null)
          TextButton(
            onPressed: _busy
                ? null
                : () => setState(() {
                      _pairingNode = null;
                      _pairingChallengeId = '';
                      _errorMessage = '';
                      _statusMessage = '';
                    }),
            child: const Text('Quay lại'),
          ),
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: const Text('Đóng'),
        ),
        if (_pairingNode != null)
          FilledButton(
            onPressed: _busy ? null : _verifyLocalOtp,
            child: const Text('Xác nhận & Kết nối'),
          )
        else if (_session == null && _pendingGoogle != null)
          FilledButton(
            onPressed: _busy ? null : _submitTotp,
            child: const Text('Xác nhận TOTP'),
          ),
      ],
    );
  }

  Widget _buildGoogleAndTotpStep(
    BuildContext context,
    ColorScheme scheme,
    TextTheme textTheme,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_pendingGoogle == null) ...[
          Text(
            'Đăng nhập tài khoản Google đã được cấp quyền để kết nối tới máy chủ local của bạn từ xa.',
            style: textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 14),
          FilledButton.icon(
            onPressed: _busy ? null : _startGoogleLogin,
            icon: const Icon(Icons.login_rounded, size: 18),
            label: const Text('Mở trình duyệt đăng nhập Google'),
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: _busy
                  ? null
                  : () => setState(
                        () => _showCustomProxyField = !_showCustomProxyField,
                      ),
              child: Text(
                _showCustomProxyField
                    ? 'Ẩn địa chỉ Proxy tùy chỉnh'
                    : 'Đổi địa chỉ máy chủ Proxy…',
              ),
            ),
          ),
          if (_showCustomProxyField) ...[
            const SizedBox(height: 6),
            TextField(
              controller: _proxyUrlCtrl,
              enabled: !_busy,
              decoration: const InputDecoration(
                labelText: 'Địa chỉ máy chủ Proxy (HTTPS)',
                hintText: defaultPublicProxyUrl,
              ),
            ),
          ],
        ] else ...[
          if (_pendingTotpSecret.isNotEmpty) ...[
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: SelectableText(
                      'Khóa TOTP lần đầu: $_pendingTotpSecret',
                      style: textTheme.bodySmall,
                    ),
                  ),
                  IconButton(
                    tooltip: 'Sao chép khóa TOTP',
                    onPressed: () => Clipboard.setData(
                      ClipboardData(text: _pendingTotpSecret),
                    ),
                    icon: const Icon(Icons.copy_rounded, size: 16),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
          ],
          TextField(
            controller: _mfaTokenCtrl,
            enabled: !_busy,
            decoration: const InputDecoration(
              labelText: 'Mã thử thách Google (mpmfa_…)',
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _totpCtrl,
            enabled: !_busy,
            keyboardType: TextInputType.number,
            autofocus: true,
            onSubmitted: (_) {
              if (!_busy) unawaited(_submitTotp());
            },
            decoration: const InputDecoration(
              labelText: 'Mã TOTP 6 chữ số (hoặc Recovery Code)',
            ),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Lần đầu kích hoạt TOTP'),
            value: _isTotpEnrollMode,
            onChanged:
                _busy ? null : (v) => setState(() => _isTotpEnrollMode = v),
          ),
        ],
      ],
    );
  }

  Widget _buildNodesStep(
    BuildContext context,
    ColorScheme scheme,
    AppStatusColors status,
    TextTheme textTheme,
  ) {
    final session = _session!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    session.email,
                    style: textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Text(
                    session.canAttachNode
                        ? 'Đã cấp quyền (tối đa ${session.maxNodes} máy)'
                        : 'Đang chờ quản trị viên duyệt gắn máy',
                    style: textTheme.bodySmall?.copyWith(
                      color: session.canAttachNode
                          ? status.success
                          : status.warning,
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: 'Làm mới danh sách máy',
              onPressed: _busy ? null : _refreshNodes,
              icon: const Icon(Icons.refresh_rounded, size: 18),
            ),
            TextButton(
              onPressed: _busy ? null : _logout,
              child: const Text('Đăng xuất'),
            ),
          ],
        ),
        if (_recoveryCodes.isNotEmpty) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '8 Mã khôi phục TOTP (chỉ hiện 1 lần — hãy lưu an toàn):',
                  style: textTheme.labelMedium,
                ),
                const SizedBox(height: 4),
                SelectableText(_recoveryCodes.join('   ')),
              ],
            ),
          ),
        ],
        const Divider(height: 20),
        Text(
          'Chọn máy chủ local để kết nối',
          style: textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 6),
        if (_nodes.isEmpty)
          Text(
            'Chưa có máy chủ local nào gắn vào tài khoản ${session.email}.',
            style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          )
        else
          for (final node in _nodes)
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: Icon(
                Icons.circle,
                size: 10,
                color: node.online ? status.success : scheme.outline,
              ),
              title: Text(
                node.name,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: Text(
                '${node.online ? 'Trực tuyến' : 'Ngoại tuyến'} · '
                '${session.edgeTokensByNode.containsKey(node.nodeId) ? 'Đã ghép cặp' : 'Cần nhập 6 số OTP local'}',
              ),
              trailing: Wrap(
                spacing: 6,
                children: [
                  if (session.edgeTokensByNode.containsKey(node.nodeId))
                    FilledButton.tonal(
                      onPressed: _busy ? null : () => _connectNode(node),
                      child: const Text('Kết nối'),
                    ),
                  OutlinedButton(
                    onPressed: _busy || !node.online
                        ? null
                        : () => _startLocalOtpPairing(node),
                    child: Text(
                      session.edgeTokensByNode.containsKey(node.nodeId)
                          ? 'OTP lại'
                          : 'Nhập OTP',
                    ),
                  ),
                ],
              ),
            ),
      ],
    );
  }

  Widget _buildLocalOtpStep(
    BuildContext context,
    ColorScheme scheme,
    TextTheme textTheme,
  ) {
    final node = _pairingNode!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Máy chủ local: ${node.name}',
          style: textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 4),
        Text(
          'Xem mã 6 chữ số trên ứng dụng Mướp Agent, thông báo desktop, hoặc menu System Tray của máy chủ local (hiệu lực 3 phút).',
          style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
        const SizedBox(height: 14),
        TextField(
          controller: _localOtpCtrl,
          enabled: !_busy,
          keyboardType: TextInputType.number,
          maxLength: 6,
          autofocus: true,
          onSubmitted: (_) {
            if (!_busy) unawaited(_verifyLocalOtp());
          },
          style: textTheme.titleLarge?.copyWith(letterSpacing: 6),
          decoration: const InputDecoration(
            labelText: 'Mã OTP 6 chữ số từ máy local',
            hintText: '000000',
            counterText: '',
          ),
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: _busy ? null : () => _startLocalOtpPairing(node),
            icon: const Icon(Icons.refresh_rounded, size: 16),
            label: const Text('Gửi lại mã 6 số mới'),
          ),
        ),
      ],
    );
  }
}
