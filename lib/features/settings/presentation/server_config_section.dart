import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/widgets/throttled_spinner.dart';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/di/app_dependencies.dart';
import 'package:muop_agent/core/network/proxy_auth_session.dart';
import 'package:muop_agent/core/state/server_address_provider.dart';
import 'package:muop_agent/core/state/setup_check_provider.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/connection/domain/connection_entities.dart';
import 'package:muop_agent/features/connection/domain/connection_repository.dart';
import 'package:muop_agent/features/connection/domain/lan_scan.dart';
import 'package:muop_agent/features/connection/domain/saved_servers.dart';
import 'package:muop_agent/features/connection/presentation/linux_uinput_install_card.dart';
import 'package:muop_agent/features/connection/presentation/wake_server_button.dart';
import 'package:muop_agent/features/proxy_auth/data/proxy_auth_api.dart';
import 'package:muop_agent/features/proxy_auth/presentation/proxy_google_login_dialog.dart';
import 'package:muop_agent/features/settings/presentation/server_restart_button.dart';
import 'package:muop_agent/features/setup/presentation/setup_flow.dart';
import 'package:muop_agent/features/permissions/presentation/mac_permissions_section.dart';
import 'package:muop_agent/features/update/domain/update_entities.dart';
import 'package:muop_agent/features/update/domain/update_repository.dart';
import 'package:muop_agent/features/update/presentation/client_update_section.dart';
import 'package:muop_agent/features/update/presentation/update_section.dart';

/// Cấu hình IP máy chủ trong màn Cài đặt: địa chỉ đang dùng, kiểm tra kết nối, quét LAN,
/// đăng nhập bằng Google (popup dialog) và danh sách máy đã kết nối trước đây.
class ServerConfigSection extends ConsumerStatefulWidget {
  const ServerConfigSection({
    super.key,
    this.proxyApi = const ProxyAuthApi(),
    this.connectionRepo,
    this.updateRepo,
  });

  final ProxyAuthApi proxyApi;
  final ConnectionRepository? connectionRepo;
  final UpdateRepository? updateRepo;

  @override
  ConsumerState<ServerConfigSection> createState() =>
      _ServerConfigSectionState();
}

class _ServerConfigSectionState extends ConsumerState<ServerConfigSection> {
  late final ConnectionRepository _connectionRepo =
      widget.connectionRepo ?? AppDependencies.connection;
  late final UpdateRepository _updateRepo =
      widget.updateRepo ?? AppDependencies.update;
  final TextEditingController ipController = TextEditingController();
  RemotePingResult? pingResult;
  bool isPinging = false;
  bool isScanning = false;
  bool scanned = false;
  int scanDone = 0;
  int scanTotal = 0;
  List<LanServer> lanServers = const [];
  List<SavedServer> saved = [];

  /// Tên máy (hostname) của từng địa chỉ đã lưu, hiện ngay dưới IP
  Map<String, String> serverNames = {};

  /// Các phiên đăng nhập Google Proxy (hỗ trợ nhiều tài khoản Google cùng lúc) và danh sách máy chủ local theo từng tài khoản
  List<ProxySessionRecord> _proxySessions = const [];
  Map<String, String> _activeAccountByOrigin = const {};
  Map<String, List<ProxyNodeItem>> _proxyNodesByAccount = const {};

  bool _socketLive = false;
  bool _serverUpdating = false;
  StreamSubscription<bool>? _liveSub;
  StreamSubscription<void>? _sessionChangesSub;
  StreamSubscription<UpdateStatus>? _updateSub;

  @override
  void initState() {
    super.initState();
    final cur = ref.read(serverAddressProvider);
    ipController.text = cur.startsWith('https://') ? '' : cur;
    _socketLive = _connectionRepo.isSocketConnected;
    _serverUpdating = _updateRepo.statusFor(cur)?.isUpdating == true;
    _liveSub = _connectionRepo.socketConnectionStream.listen((connected) {
      if (mounted) setState(() => _socketLive = connected);
      if (connected && mounted) {
        unawaited(_syncWakeInfo(ref.read(serverAddressProvider)));
      }
    });
    _updateSub = _updateRepo.statusStream.listen((status) {
      if (mounted) setState(() => _serverUpdating = status.isUpdating);
    });
    // Thiết bị bị thu hồi (Edge_Token bị bỏ) -> hiện lại nút "Nhập OTP" ngay, không chờ mở lại màn
    _sessionChangesSub = ProxyAuthSession.instance.sessionChanges.listen((_) {
      if (mounted) unawaited(_loadProxySessions());
    });
    _loadSaved();
    if (_socketLive) {
      unawaited(_syncWakeInfo(cur));
    }
    unawaited(_loadProxySessions());
  }

  @override
  void dispose() {
    _liveSub?.cancel();
    _sessionChangesSub?.cancel();
    _updateSub?.cancel();
    ipController.dispose();
    super.dispose();
  }

  ProxySessionRecord? _activeProxySessionForAddress(String addr) {
    final uri = Uri.tryParse(normalizeBaseUrl(addr));
    if (uri == null) return null;
    final origin = originKeyOf(uri);
    final activeKey = _activeAccountByOrigin[origin];
    if (activeKey != null) {
      for (final s in _proxySessions) {
        if (s.accountKey == activeKey) return s;
      }
    }
    for (final s in _proxySessions) {
      if (s.originKey == origin) return s;
    }
    return null;
  }

  Future<void> _loadProxySessions() async {
    final sessions = await ProxyAuthSession.instance.allSessions();
    final activeMap = await ProxyAuthSession.instance
        .activeAccountKeysByOrigin();
    if (mounted) {
      setState(() {
        _proxySessions = sessions;
        _activeAccountByOrigin = activeMap;
      });
    }
    final nodesMap = <String, List<ProxyNodeItem>>{};
    await Future.wait([
      for (final s in sessions)
        () async {
          try {
            final nodes = await widget.proxyApi.fetchMyNodes(
              s.proxyBaseUrl,
              accountKey: s.accountKey,
            );
            nodesMap[s.accountKey] = nodes;
          } catch (_) {}
        }(),
    ]);
    // Đọc lại bản mới nhất (đã cập nhật nodeNamesByNode cho từng tài khoản)
    final refreshed = await ProxyAuthSession.instance.allSessions();
    final refreshedActive = await ProxyAuthSession.instance
        .activeAccountKeysByOrigin();
    if (!mounted) return;
    setState(() {
      _proxySessions = refreshed;
      _activeAccountByOrigin = refreshedActive;
      _proxyNodesByAccount = nodesMap;
    });
  }

  /// Các server đã kết nối trước đây (mới nhất đứng đầu) kèm tên máy và thông tin WoL
  Future<void> _loadSaved() async {
    final list = List<SavedServer>.of(
      await _connectionRepo.loadSavedServerEntries(),
    );
    final names = await _connectionRepo.loadServerNames();
    if (mounted) {
      setState(() {
        saved = list;
        serverNames = names;
      });
    }
    // Máy đã lưu từ trước khi có tên: hỏi hostname một lần rồi ghi lại (bỏ qua Proxy URL vì lấy tên từ Proxy nodes)
    await Future.wait([
      for (final entry in list)
        if (!names.containsKey(entry.address) &&
            _activeProxySessionForAddress(entry.address) == null)
          _rememberName(entry.address),
    ]);
  }

  /// Hỏi `GET /api/wake/info` của máy chủ đang kết nối và cập nhật MAC/broadcast/wolHint đã lưu.
  Future<void> _syncWakeInfo(String addr) async {
    final clean = addr.trim();
    if (clean.isEmpty) return;
    final updated = await _connectionRepo.syncServerWakeInfo(clean);
    if (updated == null || !mounted) return;
    final refreshed = List<SavedServer>.of(
      await _connectionRepo.loadSavedServerEntries(),
    );
    if (mounted) {
      setState(() => saved = refreshed);
    }
  }

  String _cleanAddress(String addr) =>
      addr.trim().isEmpty ? defaultHostAddress : addr.trim();

  /// Dòng phụ của máy đã lưu: tên máy dưới IP, kèm "Đang dùng" nếu là máy hiện tại
  Widget? _savedSubtitle(String addr, String current) {
    final proxySess = _activeProxySessionForAddress(addr);
    final name = proxySess != null
        ? (proxySess.selectedNodeName.isNotEmpty
              ? proxySess.selectedNodeName
              : (serverNames[addr] ?? ''))
        : (serverNames[addr] ?? '');
    final parts = [if (name.isNotEmpty) name, if (addr == current) 'Đang dùng'];
    if (parts.isEmpty) return null;
    return Text(parts.join(' · '));
  }

  /// Hỏi hostname của [addr] và nhớ lại khi máy trả lời; máy offline thì bỏ qua
  Future<void> _rememberName(String addr) async {
    final res = await _connectionRepo.pingRemoteServer(addr);
    if (!res.isOnline || res.hostname.trim().isEmpty) return;
    await _connectionRepo.saveServerName(addr, res.hostname);
    if (mounted) {
      setState(() => serverNames = {...serverNames, addr: res.hostname.trim()});
    }
  }

  /// Kết nối tới [addr] (từ lịch sử, máy tìm được hoặc ô IP). Nếu máy trả lời trạng thái thì đổi máy chủ
  /// và mở luồng kiểm tra cài đặt (splash, wizard nếu cần) ngay, không chờ người dùng bấm quay lại.
  /// Máy không trả lời thì chỉ lưu địa chỉ và báo lỗi.
  Future<void> _connect(
    String addr, {
    String? knownDisplayName,
    bool bumpRevision = false,
  }) async {
    final clean = _cleanAddress(addr);
    // Chụp Navigator GỐC trước các await. Trên desktop màn này nằm trong Navigator của vùng panel
    // (lồng trong dashboard); đổi máy chủ làm dashboard dựng lại và hủy Navigator đó, push splash sẽ hụt.
    final navigator = Navigator.of(context, rootNavigator: true);
    final messenger = ScaffoldMessenger.of(context);
    final ping = await _connectionRepo.pingRemoteServer(clean);
    await _connectionRepo.saveServerAddress(clean);
    if (knownDisplayName != null && knownDisplayName.trim().isNotEmpty) {
      await _connectionRepo.saveServerName(clean, knownDisplayName.trim());
    }
    // Nối socket tới máy mới ngay, trước khi splash gửi setup:status. Nếu không, lệnh đi qua socket
    // của máy cũ (có thể đã chết, không có ack) và splash đứng ở "1/15" đến khi hết thời gian chờ.
    _connectionRepo.connectSocket(clean, forceNew: true);
    if (ping.isOnline) {
      // Đánh dấu trước khi đổi để dashboard dựng lại không mở splash lần thứ hai
      ref.read(setupCheckedAddressProvider.notifier).mark(clean);
      unawaited(_syncWakeInfo(clean));
    }
    final sameAddress = ref.read(serverAddressProvider) == clean;
    ref.read(serverAddressProvider.notifier).change(clean);
    if (bumpRevision || sameAddress) {
      ref.read(serverSwitchRevisionProvider.notifier).bump();
    }
    // Tên máy lấy nền, không chặn việc đổi kết nối (không ghi đè tên local server của Proxy bằng "Linux PC")
    if (_activeProxySessionForAddress(clean) == null) {
      unawaited(_rememberName(clean));
    }
    if (mounted) {
      await _loadSaved();
      unawaited(_loadProxySessions());
    }

    if (!ping.isOnline) {
      final reason = ping.errorMessage.isEmpty ? '' : ' (${ping.errorMessage})';
      messenger.showSnackBar(
        SnackBar(content: Text('Chưa lấy được trạng thái từ $clean$reason')),
      );
      return;
    }
    final ran = await runSetupFlow(navigator, clean);
    if (!ran) {
      messenger.showSnackBar(
        const SnackBar(
          content: Text('Đang kiểm tra một máy chủ khác, thử lại sau'),
        ),
      );
      return;
    }
    // Xong splash/wizard: nếu màn Cài đặt vẫn mở (điện thoại) thì đóng để về dashboard
    if (mounted) await Navigator.of(context).maybePop();
  }

  /// Mở hộp thoại đăng nhập Google (+ TOTP + nhập 6 số OTP local)
  Future<void> _openGoogleLoginDialog({
    String? proxyUrl,
    String? accountKey,
    ProxyNodeItem? pairNode,
    bool addAccount = false,
  }) async {
    final targetProxy = proxyUrl ?? defaultPublicProxyUrl;
    final result = await showProxyGoogleLoginDialog(
      context,
      initialProxyUrl: targetProxy,
      initialAccountKey: accountKey,
      initialPairNode: pairNode,
      addAccount: addAccount,
      api: widget.proxyApi,
    );
    await _loadProxySessions();
    if (!mounted || result == null) return;
    await ProxyAuthSession.instance.selectNode(
      result.proxyUrl,
      result.nodeId,
      nodeName: result.nodeName,
      accountKey: result.accountKey,
      activateAccount: true,
    );
    await _loadProxySessions();
    if (!mounted) return;
    await _connect(
      result.proxyUrl,
      knownDisplayName: result.nodeName,
      bumpRevision: true,
    );
  }

  Future<void> _onTapProxyNode(
    ProxySessionRecord session,
    ProxyNodeItem node,
  ) async {
    final paired = session.edgeTokensByNode.containsKey(node.nodeId);
    if (!paired) {
      await _openGoogleLoginDialog(
        proxyUrl: session.proxyBaseUrl,
        accountKey: session.accountKey,
        pairNode: node,
      );
      return;
    }
    await ProxyAuthSession.instance.selectNode(
      session.proxyBaseUrl,
      node.nodeId,
      nodeName: node.name,
      accountKey: session.accountKey,
      activateAccount: true,
    );
    await _loadProxySessions();
    if (!mounted) return;
    await _connect(
      session.proxyBaseUrl,
      knownDisplayName: node.name,
      bumpRevision: true,
    );
  }

  Future<void> _logoutOneGoogleAccount(ProxySessionRecord session) async {
    await widget.proxyApi.logoutProxy(
      session.proxyBaseUrl,
      accountKey: session.accountKey,
    );
    final remainingSameOrigin = await ProxyAuthSession.instance
        .sessionsForAddress(session.proxyBaseUrl);
    if (remainingSameOrigin.isEmpty) {
      await _connectionRepo.removeSavedServer(session.proxyBaseUrl);
    }
    await _loadSaved();
    await _loadProxySessions();
  }

  Future<void> testPing() async {
    setState(() {
      isPinging = true;
      pingResult = null;
    });
    final res = await _connectionRepo.pingRemoteServer(ipController.text);
    if (res.isOnline && res.hostname.trim().isNotEmpty) {
      await _connectionRepo.saveServerName(
        _cleanAddress(ipController.text),
        res.hostname,
      );
    }
    if (res.isOnline) {
      unawaited(_syncWakeInfo(_cleanAddress(ipController.text)));
    }
    if (!mounted) return;
    setState(() {
      isPinging = false;
      pingResult = res;
    });
    await _loadSaved();
  }

  Future<void> scanLan() async {
    setState(() {
      isScanning = true;
      scanned = false;
      scanDone = 0;
      scanTotal = 0;
      lanServers = const [];
    });
    final found = await _connectionRepo.scanLanServers(
      onProgress: (done, total) {
        if (!mounted) return;
        setState(() {
          scanDone = done;
          scanTotal = total;
        });
      },
    );
    if (!mounted) return;
    setState(() {
      isScanning = false;
      scanned = true;
      lanServers = found;
    });
  }

  String _activeServerDisplay(String serverAddress) {
    final proxySess = _activeProxySessionForAddress(serverAddress);
    if (proxySess != null) {
      final localName = proxySess.selectedNodeName.isNotEmpty
          ? proxySess.selectedNodeName
          : (serverNames[serverAddress] ?? '');
      return localName.isEmpty
          ? proxySess.email
          : '${proxySess.email} ($localName)';
    }
    final name = serverNames[serverAddress] ?? '';
    return name.isEmpty ? serverAddress : '$serverAddress ($name)';
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final serverAddress = ref.watch(serverAddressProvider);

    // Gộp danh sách máy Proxy từ TẤT CẢ tài khoản Google đã đăng nhập:
    // Dòng 1 = Email tài khoản Google, Dòng 2 = Tên máy chủ local (không hiện URL proxy)
    final proxyNodeEntries = <(ProxySessionRecord, ProxyNodeItem)>[];
    final emptyProxyAccounts = <ProxySessionRecord>[];
    final originsCoveredByProxy = <String>{};
    for (final sess in _proxySessions) {
      originsCoveredByProxy.add(sess.originKey);
      final nodes = _proxyNodesByAccount[sess.accountKey] ?? const [];
      if (nodes.isNotEmpty) {
        for (final n in nodes) {
          proxyNodeEntries.add((sess, n));
        }
      } else {
        emptyProxyAccounts.add(sess);
      }
    }

    // Các mục trong `saved`: bỏ qua URL proxy đã được đại diện bởi danh sách tài khoản Google ở trên
    final visibleSaved = saved.where((entry) {
      final uri = Uri.tryParse(normalizeBaseUrl(entry.address));
      if (uri != null && originsCoveredByProxy.contains(originKeyOf(uri))) {
        return false;
      }
      return true;
    }).toList();

    final hasServerList =
        proxyNodeEntries.isNotEmpty ||
        emptyProxyAccounts.isNotEmpty ||
        visibleSaved.isNotEmpty;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            children: [
              Text(
                'Máy chủ Rust (Socket.IO). Đang dùng: ${_activeServerDisplay(serverAddress)}',
                style: textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              MacPermissionsSection(serverAddress: serverAddress),
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color:
                      (_socketLive
                              ? context.status.success
                              : _serverUpdating
                              ? colorScheme.primary
                              : context.status.warning)
                          .withAlpha(25),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color:
                        (_socketLive
                                ? context.status.success
                                : _serverUpdating
                                ? colorScheme.primary
                                : context.status.warning)
                            .withAlpha(120),
                  ),
                ),
                child: ServerRestartButton(
                  key: ValueKey(serverAddress),
                  address: serverAddress,
                  displayName: _activeServerDisplay(serverAddress),
                  connection: _connectionRepo,
                  enabled: _socketLive && !_serverUpdating,
                  header: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _socketLive
                            ? Icons.sensors_rounded
                            : _serverUpdating
                            ? Icons.system_update_alt_rounded
                            : Icons.sync_problem_rounded,
                        size: 16,
                        color: _socketLive
                            ? context.status.success
                            : _serverUpdating
                            ? colorScheme.primary
                            : context.status.warning,
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          _socketLive
                              ? 'Socket.IO Realtime đang kết nối!'
                              : _serverUpdating
                              ? 'Đang khởi động lại để cập nhật, tự kết nối lại…'
                              : 'Đang chờ kết nối Socket.IO...',
                          style: textTheme.labelMedium?.copyWith(
                            fontWeight: FontWeight.w800,
                            color: _socketLive
                                ? context.status.success
                                : _serverUpdating
                                ? colorScheme.primary
                                : context.status.warning,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (hasServerList) ...[
                const SizedBox(height: 14),
                Text(
                  'Đã kết nối trước đây',
                  style: textTheme.labelLarge?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                // Máy chủ qua Google Proxy (hỗ trợ nhiều tài khoản Google): Dòng 1 = Email, Dòng 2 = Tên local server
                for (final entry in proxyNodeEntries)
                  _buildProxyNodeRow(
                    context,
                    entry.$1,
                    entry.$2,
                    serverAddress,
                  ),
                // Tài khoản Google đã đăng nhập nhưng chưa tải được node hoặc chưa có máy local nào
                for (final sess in emptyProxyAccounts)
                  _buildProxyAccountFallbackRow(context, sess, serverAddress),
                // Máy chủ LAN / đã lưu trước đây
                for (final entry in visibleSaved)
                  _buildSavedServerRow(context, entry, serverAddress),
                const Divider(height: 20),
              ] else
                const SizedBox(height: 14),
              TextField(
                controller: ipController,
                keyboardType: TextInputType.url,
                decoration: InputDecoration(
                  labelText: 'Địa chỉ IP máy chủ (cổng 8787)',
                  hintText: 'localhost',
                  prefixIcon: const Icon(Icons.dns_rounded),
                  suffixIcon: IconButton(
                    icon: const Icon(Icons.clear_rounded, size: 18),
                    onPressed: () => ipController.clear(),
                  ),
                  filled: true,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: isPinging ? null : testPing,
                  icon: isPinging
                      ? const ThrottledSpinner(size: 14, strokeWidth: 2)
                      : const Icon(Icons.network_check_rounded, size: 17),
                  label: Text(
                    isPinging ? 'Đang kiểm tra...' : 'Kiểm tra kết nối',
                  ),
                ),
              ),
              if (pingResult != null) ...[
                const SizedBox(height: 10),
                Text(
                  pingResult!.isOnline
                      ? '✓ Kết nối thành công tới ${pingResult!.hostname} (${pingResult!.latencyMs}ms)'
                      : '✕ Lỗi kết nối: ${pingResult!.errorMessage}',
                  style: textTheme.bodySmall?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: pingResult!.isOnline
                        ? context.status.success
                        : context.scheme.error,
                  ),
                ),
              ],
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: isScanning ? null : scanLan,
                  icon: isScanning
                      ? const ThrottledSpinner(size: 14, strokeWidth: 2)
                      : const Icon(Icons.wifi_find_rounded, size: 17),
                  label: Text(
                    isScanning
                        ? (scanTotal == 0
                              ? 'Đang quét…'
                              : 'Đang quét $scanDone/$scanTotal…')
                        : 'Quét mạng LAN tìm máy chủ',
                  ),
                ),
              ),
              const SizedBox(height: 10),
              // Nút Đăng nhập / Thêm tài khoản Google đặt ngay dưới nút Quét mạng LAN (hỗ trợ nhiều tài khoản Google)
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: () =>
                      unawaited(_openGoogleLoginDialog(addAccount: true)),
                  icon: Icon(
                    _proxySessions.isEmpty
                        ? Icons.login_rounded
                        : Icons.person_add_alt_1_rounded,
                    size: 17,
                  ),
                  label: Text(
                    _proxySessions.isEmpty
                        ? 'Đăng nhập bằng Google'
                        : 'Thêm tài khoản Google (${_proxySessions.length} đã đăng nhập)',
                  ),
                ),
              ),
              if (scanned) ...[
                const SizedBox(height: 8),
                if (lanServers.isEmpty)
                  Text(
                    'Không tìm thấy máy chủ muop-agent nào trên mạng LAN (cổng 8787).',
                    style: textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  )
                else ...[
                  Text(
                    'Tìm thấy ${lanServers.length} máy chủ (bấm để kết nối)',
                    style: textTheme.labelLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  for (final server in lanServers)
                    ListTile(
                      dense: true,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                      leading: Icon(
                        Icons.dns_rounded,
                        size: 20,
                        color: colorScheme.primary,
                      ),
                      title: Text(
                        server.ip,
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      subtitle: server.hostname.isEmpty
                          ? null
                          : Text(server.hostname),
                      onTap: () {
                        unawaited(_connect(server.ip));
                      },
                    ),
                ],
              ],
              const Divider(height: 24),
              UpdateSection(
                serverAddress: serverAddress,
                repository: _updateRepo,
              ),
              if (clientPlatformOf() != null) ...[
                const SizedBox(height: 12),
                ClientUpdateSection(
                  serverAddress: serverAddress,
                  repository: _updateRepo,
                ),
              ],
              const SizedBox(height: 8),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Align(
            alignment: Alignment.centerRight,
            child: FilledButton(
              onPressed: () => _connect(ipController.text),
              child: const Text('Kết nối'),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildProxyNodeRow(
    BuildContext context,
    ProxySessionRecord session,
    ProxyNodeItem node,
    String currentServerAddress,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final activeForOrigin = _activeAccountByOrigin[session.originKey];
    final isCurrent =
        normalizeBaseUrl(currentServerAddress) ==
            normalizeBaseUrl(session.proxyBaseUrl) &&
        (activeForOrigin == null || activeForOrigin == session.accountKey) &&
        session.selectedNodeId == node.nodeId;
    final paired = session.edgeTokensByNode.containsKey(node.nodeId);
    final statusParts = <String>[
      node.name,
      if (isCurrent) 'Đang dùng',
      if (!node.online) 'Ngoại tuyến' else if (!paired) 'Nhập OTP local',
    ];
    final tile = ListTile(
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
      leading: Icon(
        isCurrent
            ? Icons.check_circle_rounded
            : paired
            ? Icons.cloud_done_outlined
            : Icons.cloud_queue_rounded,
        size: 20,
        color: isCurrent
            ? context.status.success
            : node.online
            ? colorScheme.primary
            : colorScheme.onSurfaceVariant,
      ),
      // Dòng 1: email tài khoản Google (không hiện URL proxy)
      title: Text(
        session.email,
        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
      ),
      // Dòng 2: tên của local server
      subtitle: Text(statusParts.join(' · ')),
      onTap: () => unawaited(_onTapProxyNode(session, node)),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!paired && node.online)
            TextButton(
              onPressed: () => unawaited(
                _openGoogleLoginDialog(
                  proxyUrl: session.proxyBaseUrl,
                  accountKey: session.accountKey,
                  pairNode: node,
                ),
              ),
              child: const Text('Nhập OTP'),
            ),
          IconButton(
            tooltip: 'Đăng xuất tài khoản ${session.email}',
            icon: Icon(
              Icons.delete_outline_rounded,
              size: 18,
              color: colorScheme.error,
            ),
            onPressed: () => unawaited(_logoutOneGoogleAccount(session)),
          ),
        ],
      ),
    );
    if (!isCurrent || !_socketLive) return tile;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        tile,
        Padding(
          padding: const EdgeInsets.only(left: 40, right: 8, top: 6),
          child: LinuxUinputInstallCard(
            serverAddress: currentServerAddress,
            isConnected: true,
            hideWhenUnsupported: true,
          ),
        ),
      ],
    );
  }

  Widget _buildProxyAccountFallbackRow(
    BuildContext context,
    ProxySessionRecord session,
    String currentServerAddress,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final activeForOrigin = _activeAccountByOrigin[session.originKey];
    final isCurrent =
        normalizeBaseUrl(currentServerAddress) ==
            normalizeBaseUrl(session.proxyBaseUrl) &&
        activeForOrigin == session.accountKey;
    final cachedName = session.selectedNodeName;
    final subtitleText = cachedName.isNotEmpty
        ? '$cachedName${isCurrent ? ' · Đang dùng' : ''}'
        : (session.canAttachNode
              ? 'Chưa có máy chủ local nào trực tuyến'
              : 'Chờ quản trị viên cấp quyền gắn server local');
    return ListTile(
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
      leading: Icon(
        isCurrent ? Icons.check_circle_rounded : Icons.cloud_outlined,
        size: 20,
        color: isCurrent
            ? context.status.success
            : colorScheme.onSurfaceVariant,
      ),
      title: Text(
        session.email,
        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
      ),
      subtitle: Text(subtitleText),
      onTap: () => unawaited(
        _openGoogleLoginDialog(
          proxyUrl: session.proxyBaseUrl,
          accountKey: session.accountKey,
        ),
      ),
      trailing: IconButton(
        tooltip: 'Đăng xuất tài khoản ${session.email}',
        icon: Icon(
          Icons.delete_outline_rounded,
          size: 18,
          color: colorScheme.error,
        ),
        onPressed: () => unawaited(_logoutOneGoogleAccount(session)),
      ),
    );
  }

  Widget _buildSavedServerRow(
    BuildContext context,
    SavedServer entry,
    String currentServerAddress,
  ) {
    final addr = entry.address;
    final colorScheme = Theme.of(context).colorScheme;
    final proxySess = _activeProxySessionForAddress(addr);
    final isGoogle = proxySess != null;
    final titleText = isGoogle ? proxySess.email : addr;
    final isCurrent = addr == currentServerAddress;
    final isConnected = isCurrent && _socketLive;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        ListTile(
          dense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: 4),
          leading: Icon(
            isCurrent
                ? Icons.check_circle_rounded
                : isGoogle
                ? Icons.cloud_done_outlined
                : Icons.dns_outlined,
            size: 20,
            color: isCurrent
                ? context.status.success
                : colorScheme.onSurfaceVariant,
          ),
          title: Text(
            titleText,
            style: TextStyle(
              fontFamily: isGoogle ? null : 'monospace',
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
          subtitle: _savedSubtitle(addr, currentServerAddress),
          onTap: () => unawaited(_connect(addr)),
          trailing: IconButton(
            tooltip: 'Xóa khỏi danh sách',
            icon: Icon(
              Icons.delete_outline_rounded,
              size: 18,
              color: colorScheme.error,
            ),
            onPressed: () async {
              await _connectionRepo.removeSavedServer(addr);
              if (isGoogle) {
                await _logoutOneGoogleAccount(proxySess);
              }
              if (mounted) {
                setState(() {
                  saved.removeWhere((s) => s.address == addr);
                });
              }
            },
          ),
        ),
        if (!isGoogle &&
            isConnected &&
            (entry.needsWolChecklist || entry.platform == 'linux'))
          Padding(
            padding: const EdgeInsets.only(left: 40, right: 8, top: 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (entry.needsWolChecklist)
                  WolChecklistCard(
                    wolHint: entry.wolHint ?? 'unknown',
                    platform: entry.platform,
                    nicName: entry.nicName,
                    serverAddress: addr,
                    isConnected: isConnected,
                    onRefreshStatus: () => _syncWakeInfo(addr),
                  ),
                if (entry.needsWolChecklist && entry.platform == 'linux')
                  const SizedBox(height: 6),
                if (entry.platform == 'linux')
                  LinuxUinputInstallCard(
                    serverAddress: addr,
                    isConnected: isConnected,
                  ),
              ],
            ),
          ),
      ],
    );
  }
}
