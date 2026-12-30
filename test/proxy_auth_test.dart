import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/proxy_auth_session.dart';
import 'package:muop_agent/core/storage/secure_credential_store.dart';
import 'package:muop_agent/core/theme/app_theme.dart';
import 'package:muop_agent/features/connection/domain/connection_entities.dart';
import 'package:muop_agent/features/connection/domain/connection_repository.dart';
import 'package:muop_agent/features/connection/domain/lan_scan.dart';
import 'package:muop_agent/features/proxy_auth/data/proxy_auth_api.dart';
import 'package:muop_agent/features/proxy_auth/presentation/proxy_access_section.dart';
import 'package:muop_agent/features/proxy_auth/presentation/proxy_global_banner.dart';
import 'package:muop_agent/features/proxy_auth/presentation/proxy_google_login_dialog.dart';
import 'package:muop_agent/features/settings/presentation/server_config_section.dart';

class _FakeProxyAuthApi extends ProxyAuthApi {
  _FakeProxyAuthApi({
    this.localStatus,
    this.pendingOtp,
    this.nodes = const [],
    this.nodesByAccount = const {},
  });

  LocalProxyStatusView? localStatus;
  final LocalOtpPendingView? pendingOtp;
  final List<ProxyNodeItem> nodes;
  final Map<String, List<ProxyNodeItem>> nodesByAccount;
  bool rejectedOtp = false;
  bool? toggledEnabled;
  String? lastChallengeNodeId;
  String? lastVerifiedOtp;

  @override
  Future<String> requestLocalOtpChallenge(
    String proxyAddress,
    String nodeId, {
    String deviceName = '',
    String? accountKey,
  }) async {
    lastChallengeNodeId = nodeId;
    return 'ch-dialog-1';
  }

  @override
  Future<String> verifyLocalOtp(
    String proxyAddress,
    String nodeId, {
    required String challengeId,
    required String otpCode,
    String? accountKey,
  }) async {
    lastVerifiedOtp = otpCode.trim();
    return 'mpet_paired_ok';
  }

  @override
  Future<LocalProxyStatusView?> fetchLocalProxyStatus(String serverAddress) async =>
      localStatus;

  @override
  Future<void> toggleLocalProxy(
    String serverAddress, {
    required bool enabled,
  }) async {
    toggledEnabled = enabled;
    final cur = localStatus;
    if (cur != null) {
      localStatus = LocalProxyStatusView(
        configured: cur.configured,
        enabled: enabled,
        connected: enabled ? cur.connected : false,
        proxyUrl: cur.proxyUrl,
        nodeId: cur.nodeId,
        nodeName: cur.nodeName,
        ownerEmail: cur.ownerEmail,
      );
    }
  }

  @override
  Future<LocalOtpPendingView?> fetchLocalPendingOtp(String serverAddress) async =>
      rejectedOtp ? null : pendingOtp;

  @override
  Future<void> rejectLocalPendingOtp(String serverAddress) async {
    rejectedOtp = true;
  }

  @override
  Future<List<LocalTrustedDeviceItem>> fetchLocalTrustedDevices(
    String serverAddress,
  ) async =>
      const [];

  @override
  Future<List<ProxyNodeItem>> fetchMyNodes(
    String proxyAddress, {
    String? accountKey,
  }) async {
    if (accountKey != null && nodesByAccount.containsKey(accountKey)) {
      return nodesByAccount[accountKey]!;
    }
    return nodes;
  }

  @override
  Future<ProxySessionRecord?> refreshMe(
    String proxyAddress, {
    String? accountKey,
  }) async =>
      ProxyAuthSession.instance.sessionForAddress(
        proxyAddress,
        accountKey: accountKey,
      );

  @override
  Future<void> logoutProxy(
    String proxyAddress, {
    String? accountKey,
  }) async {
    await ProxyAuthSession.instance.clearSession(
      proxyAddress,
      accountKey: accountKey,
    );
  }
}

class _FakeConnectionRepository implements ConnectionRepository {
  _FakeConnectionRepository({
    this.savedServers = const [],
    this.serverNames = const {},
  });

  final List<String> savedServers;
  final Map<String, String> serverNames;

  @override
  bool get isSocketConnected => true;

  @override
  Stream<bool> get socketConnectionStream => const Stream<bool>.empty();

  @override
  Future<String> loadSavedServerAddress() async => 'localhost:8787';

  @override
  Future<void> saveServerAddress(String address) async {}

  @override
  Future<List<String>> loadSavedServers() async => List<String>.of(savedServers);

  @override
  Future<void> removeSavedServer(String address) async {}

  @override
  Future<Map<String, String>> loadServerNames() async =>
      Map<String, String>.of(serverNames);

  @override
  Future<void> saveServerName(String address, String name) async {}

  @override
  Future<RemotePingResult> pingRemoteServer(String address) async =>
      const RemotePingResult(
        isOnline: true,
        latencyMs: 5,
        hostname: 'local-host',
      );

  @override
  Future<List<LanServer>> scanLanServers({
    void Function(int done, int total)? onProgress,
  }) async =>
      const [];

  @override
  void connectSocket(String address, {bool forceNew = false}) {}

  @override
  void disconnectSocket() {}
}

void main() {
  setUp(() {
    SecureCredentialStore.memoryOverride = <String, dynamic>{};
    ProxyAuthSession.instance.resetForTest();
  });

  tearDown(() {
    SecureCredentialStore.memoryOverride = null;
    ProxyAuthSession.instance.resetForTest();
  });

  test('normalizeBaseUrl giữ cổng 443 mặc định cho HTTPS và giữ :8787 cho HTTP/LAN', () {
    expect(
      normalizeBaseUrl('https://proxy.example.com'),
      'https://proxy.example.com',
    );
    expect(
      normalizeBaseUrl('https://proxy.example.com/'),
      'https://proxy.example.com',
    );
    expect(
      normalizeBaseUrl('192.168.1.10'),
      'http://192.168.1.10:8787',
    );
    expect(
      normalizeBaseUrl('http://192.168.1.10'),
      'http://192.168.1.10:8787',
    );
  });

  test('ProxyAuthSession ký đầy đủ 6 header bảo mật & xác minh được bằng Ed25519', () async {
    final session = ProxyAuthSession.instance;
    const proxyOrigin = 'https://proxy.example.com';

    // 1. Kết nối LAN không đăng nhập Proxy -> trả rỗng, không ảnh hưởng LAN cũ
    final lanHeaders = await session.signedHeadersFor(
      'GET',
      Uri.parse('http://192.168.1.10:8787/api/sessions'),
    );
    expect(lanHeaders, isEmpty);

    // 2. Lưu phiên Proxy kèm Edge_Token
    await session.saveSession(
      const ProxySessionRecord(
        originKey: proxyOrigin,
        proxyBaseUrl: proxyOrigin,
        deviceId: 'dev-99',
        accessToken: 'mpat_test_token',
        refreshToken: 'mprt_test_refresh',
        userId: 'u-1',
        email: 'john@gmail.com',
        displayName: 'John',
        role: 'super_admin',
        canAttachNode: true,
        maxNodes: 3,
        selectedNodeId: 'node-1',
        edgeTokensByNode: {'node-1': 'mpet_edge_secret'},
      ),
    );

    // 3. Tuyến ghép cặp 6 số OTP không gửi Edge_Token hay Ed25519
    final pairHeaders = await session.signedHeadersFor(
      'POST',
      Uri.parse('$proxyOrigin/api/local-auth/challenge'),
    );
    expect(pairHeaders['authorization'], 'Bearer mpat_test_token');
    expect(pairHeaders['x-muop-node'], 'node-1');
    expect(pairHeaders.containsKey('x-muop-edge-token'), isFalse);
    expect(pairHeaders.containsKey('x-muop-local-sig'), isFalse);

    // 4. Tuyến API thường mang đủ 6 header + chữ ký Ed25519 khớp thân body (chống MITM Proxy)
    final body = Uint8List.fromList(utf8.encode('{"cmd":"ls"}'));
    final uri = Uri.parse('$proxyOrigin/api/ssh/exec?host=1');
    final signed = await session.signedHeadersFor('POST', uri, bodyBytes: body);
    expect(signed['authorization'], 'Bearer mpat_test_token');
    expect(signed['x-muop-node'], 'node-1');
    expect(signed['x-muop-edge-token'], 'mpet_edge_secret');
    expect(signed['x-muop-local-device'], 'dev-99');
    expect(signed['x-muop-local-ts'], isNotEmpty);
    expect(signed['x-muop-local-nonce'], isNotEmpty);
    expect(signed['x-muop-local-sig'], isNotEmpty);

    // Xác minh ngược lại bằng Ed25519 public key khớp đúng công thức của server/src/local_auth/verify.rs
    final pubB64 = await session.getEd25519PublicKeyB64();
    final pubBytes = base64Url.decode(base64Url.normalize(pubB64));
    final sigBytes =
        base64Url.decode(base64Url.normalize(signed['x-muop-local-sig']!));
    final bodyHash = (await Sha256().hash(body))
        .bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    final expectedPayload =
        'node-1\n${signed['x-muop-local-ts']}\n${signed['x-muop-local-nonce']}\nPOST\n/api/ssh/exec?host=1\n$bodyHash';
    final ok = await Ed25519().verify(
      utf8.encode(expectedPayload),
      signature: Signature(
        sigBytes,
        publicKey: SimplePublicKey(pubBytes, type: KeyPairType.ed25519),
      ),
    );
    expect(ok, isTrue);

    // 5. Proof-of-Possession cho 6 số OTP local
    final popB64 = await session.signLocalOtpProof('ch-1', '482 917');
    final popBytes = base64Url.decode(base64Url.normalize(popB64));
    final popOk = await Ed25519().verify(
      utf8.encode('ch-1\n482917\n$pubB64'),
      signature: Signature(
        popBytes,
        publicKey: SimplePublicKey(pubBytes, type: KeyPairType.ed25519),
      ),
    );
    expect(popOk, isTrue);
  });

  test('Hỗ trợ đầy đủ đường dẫn tiền tố /proxy (Cloudflare rule https://agents.muop.vn/proxy/*)', () async {
    const proxyUrl = 'https://agents.muop.vn/proxy';
    expect(normalizeBaseUrl('$proxyUrl/'), proxyUrl);
    expect(
      proxyControlUri(proxyUrl, '/auth/google/start'),
      Uri.parse('https://agents.muop.vn/proxy/v1/auth/google/start'),
    );
    expect(
      proxyControlUri('https://agents.muop.vn', '/auth/google/start'),
      Uri.parse('https://agents.muop.vn/proxy/v1/auth/google/start'),
    );
    final sio = socketIoEndpointFor(proxyUrl);
    expect(sio.origin, 'https://agents.muop.vn');
    expect(sio.path, '/proxy/socket.io/');

    final session = ProxyAuthSession.instance;
    await session.saveSession(
      const ProxySessionRecord(
        originKey: 'https://agents.muop.vn',
        proxyBaseUrl: proxyUrl,
        deviceId: 'dev-cf',
        accessToken: 'mpat_cf',
        refreshToken: 'mprt_cf',
        userId: 'u-cf',
        email: 'john@gmail.com',
        displayName: 'John',
        role: 'owner',
        canAttachNode: true,
        maxNodes: 3,
        selectedNodeId: 'node-cf',
        edgeTokensByNode: {'node-cf': 'mpet_cf_edge'},
      ),
    );

    // Tuyến ghép cặp dưới /proxy/api/local-auth/challenge không gắn Edge_Token hay Ed25519
    final pairHeaders = await session.signedHeadersFor(
      'POST',
      Uri.parse('$proxyUrl/api/local-auth/challenge'),
    );
    expect(pairHeaders['x-muop-node'], 'node-cf');
    expect(pairHeaders.containsKey('x-muop-edge-token'), isFalse);
    expect(pairHeaders.containsKey('x-muop-local-sig'), isFalse);

    // Tuyến API thường dưới /proxy/api/... phải ký Ed25519 theo đường dẫn local đã cắt `/proxy`!
    final body = Uint8List.fromList(utf8.encode('{"ping":1}'));
    final signed = await session.signedHeadersFor(
      'POST',
      Uri.parse('$proxyUrl/api/chat/send?x=1'),
      bodyBytes: body,
    );
    final pubB64 = await session.getEd25519PublicKeyB64();
    final pubBytes = base64Url.decode(base64Url.normalize(pubB64));
    final sigBytes =
        base64Url.decode(base64Url.normalize(signed['x-muop-local-sig']!));
    final bodyHash = (await Sha256().hash(body))
        .bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    final expectedLocalPayload =
        'node-cf\n${signed['x-muop-local-ts']}\n${signed['x-muop-local-nonce']}\nPOST\n/api/chat/send?x=1\n$bodyHash';
    final verified = await Ed25519().verify(
      utf8.encode(expectedLocalPayload),
      signature: Signature(
        sigBytes,
        publicKey: SimplePublicKey(pubBytes, type: KeyPairType.ed25519),
      ),
    );
    expect(verified, isTrue);
  });

  testWidgets('ProxyAccessSection (tab Proxy) chỉ hiện tunnel local + cấp mã 6 số OTP + toggle tunnel', (
    tester,
  ) async {
    const proxyOrigin = 'https://proxy.example.com';
    final fakeApi = _FakeProxyAuthApi(
      localStatus: const LocalProxyStatusView(
        configured: true,
        enabled: true,
        connected: true,
        proxyUrl: proxyOrigin,
        nodeId: 'node-1',
        nodeName: 'PC Nha',
        ownerEmail: 'owner@gmail.com',
      ),
      pendingOtp: const LocalOtpPendingView(
        challengeId: 'ch-1',
        otpCode: '482917',
        deviceId: 'dev-new',
        deviceName: 'Pixel 9',
        platform: 'android',
        email: 'owner@gmail.com',
        actorIp: '203.0.113.5',
        remainingSecs: 150,
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark().copyWith(
          extensions: const [AppStatusColors.dark],
        ),
        home: Scaffold(
          body: ProxyAccessSection(
            serverAddress: 'localhost:8787',
            api: fakeApi,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Kiểm tra banner 6 số OTP local hiện rõ + đồng hồ đếm ngược 2:30
    expect(find.text('482917'), findsOneWidget);
    expect(find.textContaining('Còn 2:30'), findsOneWidget);
    expect(find.text('Từ chối ngay'), findsOneWidget);
    // Kiểm tra nút tạm tắt tunnel
    expect(find.text('Tạm tắt tunnel'), findsOneWidget);
    // Tab Proxy không còn chứa khu vực đăng nhập App từ xa
    expect(find.text('Bước 1: Đăng nhập bằng Google'), findsNothing);

    // Bấm "Tạm tắt tunnel" -> đối soát GET chuyển sang "Bật lại tunnel"
    await tester.tap(find.text('Tạm tắt tunnel'));
    await tester.pumpAndSettle();
    expect(fakeApi.toggledEnabled, isFalse);
    expect(find.text('Bật lại tunnel'), findsOneWidget);

    // Bấm "Từ chối ngay" -> đối soát GET xóa banner mã 6 số
    await tester.tap(find.text('Từ chối ngay'));
    await tester.pumpAndSettle();
    expect(fakeApi.rejectedOtp, isTrue);
    expect(find.text('482917'), findsNothing);
  });

  test('ProxyAuthSession hỗ trợ nhiều tài khoản Google cùng dùng chung 1 Proxy và chuyển đổi độc lập', () async {
    const proxyUrl = 'https://agents.muop.vn/proxy';
    const origin = 'https://agents.muop.vn';
    final store = ProxyAuthSession.instance;

    const alice = ProxySessionRecord(
      originKey: origin,
      proxyBaseUrl: proxyUrl,
      deviceId: 'dev-alice',
      accessToken: 'mpat_alice',
      refreshToken: 'mprt_alice',
      userId: 'u-alice',
      email: 'alice@gmail.com',
      displayName: 'Alice',
      role: 'owner',
      canAttachNode: true,
      maxNodes: 3,
      selectedNodeId: 'node-alice',
      edgeTokensByNode: {'node-alice': 'mpet_alice'},
      nodeNamesByNode: {'node-alice': 'PC-Alice'},
    );
    const bob = ProxySessionRecord(
      originKey: origin,
      proxyBaseUrl: proxyUrl,
      deviceId: 'dev-bob',
      accessToken: 'mpat_bob',
      refreshToken: 'mprt_bob',
      userId: 'u-bob',
      email: 'bob@gmail.com',
      displayName: 'Bob',
      role: 'owner',
      canAttachNode: true,
      maxNodes: 3,
      selectedNodeId: 'node-bob',
      edgeTokensByNode: {'node-bob': 'mpet_bob'},
      nodeNamesByNode: {'node-bob': 'Mac-Bob'},
    );

    await store.saveSession(alice);
    await store.saveSession(bob);

    final all = await store.allSessions();
    expect(all.length, 2);

    // Đang active ở Bob (lưu sau cùng)
    final bobHeaders = await store.signedHeadersFor(
      'GET',
      Uri.parse('$proxyUrl/api/sessions'),
    );
    expect(bobHeaders['authorization'], 'Bearer mpat_bob');
    expect(bobHeaders['x-muop-node'], 'node-bob');
    expect(bobHeaders['x-muop-edge-token'], 'mpet_bob');

    // Chuyển sang Alice + node-alice
    await store.selectNode(
      proxyUrl,
      'node-alice',
      nodeName: 'PC-Alice',
      accountKey: alice.accountKey,
      activateAccount: true,
    );
    final aliceHeaders = await store.signedHeadersFor(
      'GET',
      Uri.parse('$proxyUrl/api/sessions'),
    );
    expect(aliceHeaders['authorization'], 'Bearer mpat_alice');
    expect(aliceHeaders['x-muop-node'], 'node-alice');
    expect(aliceHeaders['x-muop-edge-token'], 'mpet_alice');

    // Gọi control API riêng cho Bob không làm đổi active account của Alice
    final bobCtrlHeaders = await store.signedHeadersFor(
      'GET',
      Uri.parse('$proxyUrl/v1/nodes'),
      accountKey: bob.accountKey,
    );
    expect(bobCtrlHeaders['authorization'], 'Bearer mpat_bob');
    expect(
      store.activeAccountKeyForOriginSync(origin),
      alice.accountKey,
    );

    // Đăng xuất riêng Alice -> Bob vẫn còn và tự thành active
    await store.clearSession(proxyUrl, accountKey: alice.accountKey);
    expect((await store.allSessions()).length, 1);
    final remaining = await store.sessionForAddress(proxyUrl);
    expect(remaining?.email, 'bob@gmail.com');
  });

  testWidgets(
      'ServerConfigSection hỗ trợ nhiều tài khoản Google, bỏ card, nút Google dưới Quét LAN và hiện email / tên local server', (
    tester,
  ) async {
    const proxyOrigin = 'https://agents.muop.vn/proxy';
    const alice = ProxySessionRecord(
      originKey: 'https://agents.muop.vn',
      proxyBaseUrl: proxyOrigin,
      deviceId: 'dev-alice',
      accessToken: 'mpat_alice',
      refreshToken: 'mprt_alice',
      userId: 'u-1',
      email: 'owner@gmail.com',
      displayName: 'Owner',
      role: 'owner',
      canAttachNode: true,
      maxNodes: 3,
      selectedNodeId: 'node-1',
      edgeTokensByNode: {'node-1': 'mpet_ok'},
      nodeNamesByNode: {'node-1': 'ASRock-X99-Server'},
    );
    const bob = ProxySessionRecord(
      originKey: 'https://agents.muop.vn',
      proxyBaseUrl: proxyOrigin,
      deviceId: 'dev-bob',
      accessToken: 'mpat_bob',
      refreshToken: 'mprt_bob',
      userId: 'u-2',
      email: 'work@gmail.com',
      displayName: 'Work',
      role: 'owner',
      canAttachNode: true,
      maxNodes: 3,
      selectedNodeId: 'node-2',
      edgeTokensByNode: {'node-2': 'mpet_ok_2'},
      nodeNamesByNode: {'node-2': 'MacMini-Office'},
    );
    await ProxyAuthSession.instance.saveSession(alice);
    await ProxyAuthSession.instance.saveSession(bob);

    final fakeApi = _FakeProxyAuthApi(
      nodesByAccount: {
        alice.accountKey: const [
          ProxyNodeItem(
            nodeId: 'node-1',
            name: 'ASRock-X99-Server',
            hostname: 'asrock-x99',
            role: 'owner',
            online: true,
            allowDangerControl: true,
          ),
        ],
        bob.accountKey: const [
          ProxyNodeItem(
            nodeId: 'node-2',
            name: 'MacMini-Office',
            hostname: 'macmini-office',
            role: 'owner',
            online: true,
            allowDangerControl: true,
          ),
        ],
      },
    );
    final fakeConn = _FakeConnectionRepository(
      savedServers: [proxyOrigin, '192.168.1.50:8787'],
      serverNames: {'192.168.1.50:8787': 'Lan-Workstation'},
    );

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: ThemeData.dark().copyWith(
            extensions: const [AppStatusColors.dark],
          ),
          home: Scaffold(
            body: ServerConfigSection(
              proxyApi: fakeApi,
              connectionRepo: fakeConn,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Không còn card "Kết nối từ xa qua Proxy"
    expect(find.text('Kết nối từ xa qua Proxy'), findsNothing);

    // Nút "Thêm tài khoản Google (2 đã đăng nhập)" nằm ngay bên dưới nút "Quét mạng LAN tìm máy chủ"
    final lanBtnFinder = find.text('Quét mạng LAN tìm máy chủ');
    final googleBtnFinder = find.text('Thêm tài khoản Google (2 đã đăng nhập)');
    // Card "Quyền macOS" nằm trên đầu danh sách nên nút Google có thể chưa được dựng (ListView lazy): cuộn tới đó
    await tester.scrollUntilVisible(
      googleBtnFinder,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(lanBtnFinder, findsOneWidget);
    expect(googleBtnFinder, findsOneWidget);
    expect(
      tester.getTopLeft(googleBtnFinder).dy,
      greaterThan(tester.getTopLeft(lanBtnFinder).dy),
    );

    // Danh sách hiển thị CẢ 2 tài khoản Google: Dòng 1 = email (không hiện URL proxy), Dòng 2 = tên local server
    expect(find.text('owner@gmail.com'), findsOneWidget);
    expect(find.text('ASRock-X99-Server'), findsOneWidget);
    expect(find.text('work@gmail.com'), findsOneWidget);
    expect(find.text('MacMini-Office'), findsOneWidget);
    expect(find.text(proxyOrigin), findsNothing);
    // Máy LAN vẫn giữ nguyên
    expect(find.text('192.168.1.50:8787'), findsOneWidget);
    expect(find.text('Lan-Workstation'), findsOneWidget);

    // Bấm "Thêm tài khoản Google" -> mở popup thẳng bước đăng nhập Google mới (không ghi đè 2 tài khoản cũ)
    await tester.ensureVisible(googleBtnFinder);
    await tester.pumpAndSettle();
    await tester.tap(googleBtnFinder);
    await tester.pumpAndSettle();
    expect(find.text('Mở trình duyệt đăng nhập Google'), findsOneWidget);
    await tester.tap(find.text('Đóng'));
    await tester.pumpAndSettle();
  });

  testWidgets(
      'showProxyGoogleLoginDialog mở popup nhập mã 6 số OTP từ local server và trả về kết quả kết nối', (
    tester,
  ) async {
    const proxyOrigin = 'https://agents.muop.vn/proxy';
    await ProxyAuthSession.instance.saveSession(
      const ProxySessionRecord(
        originKey: 'https://agents.muop.vn',
        proxyBaseUrl: proxyOrigin,
        deviceId: 'dev-client',
        accessToken: 'mpat_client',
        refreshToken: 'mprt_client',
        userId: 'u-1',
        email: 'owner@gmail.com',
        displayName: 'Owner',
        role: 'owner',
        canAttachNode: true,
        maxNodes: 3,
        selectedNodeId: '',
        edgeTokensByNode: {},
      ),
    );
    const node = ProxyNodeItem(
      nodeId: 'node-local-1',
      name: 'PC-Local-Office',
      hostname: 'pc-office',
      role: 'owner',
      online: true,
      allowDangerControl: true,
    );
    final fakeApi = _FakeProxyAuthApi(nodes: const [node]);
    ProxyDialogConnectResult? result;

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark().copyWith(
          extensions: const [AppStatusColors.dark],
        ),
        home: Scaffold(
          body: Builder(
            builder: (ctx) => FilledButton(
              onPressed: () async {
                result = await showProxyGoogleLoginDialog(
                  ctx,
                  initialProxyUrl: proxyOrigin,
                  initialPairNode: node,
                  api: fakeApi,
                );
              },
              child: const Text('Mở popup'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Mở popup'));
    await tester.pumpAndSettle();

    // Dialog hiển thị bước nhập 6 số OTP local + nhắc đủ 3 kênh gồm System Tray
    expect(find.text('Nhập mã 6 số OTP từ máy local'), findsOneWidget);
    expect(find.textContaining('PC-Local-Office'), findsWidgets);
    expect(find.textContaining('System Tray'), findsWidgets);
    expect(fakeApi.lastChallengeNodeId, 'node-local-1');

    // Nhập mã 6 số OTP và bấm Xác nhận & Kết nối
    await tester.enterText(find.byType(TextField), '482917');
    await tester.tap(find.text('Xác nhận & Kết nối'));
    await tester.pumpAndSettle();

    expect(fakeApi.lastVerifiedOtp, '482917');
    expect(result, isNotNull);
    expect(result!.nodeId, 'node-local-1');
    expect(result!.nodeName, 'PC-Local-Office');
    expect(result!.email, 'owner@gmail.com');
  });

  testWidgets('ProxyAccessSection tự cập nhật ngay qua Socket.IO proxy:status khi TOTP xác nhận xong', (
    tester,
  ) async {
    final statusCtrl = StreamController<dynamic>.broadcast();
    final pairReqCtrl = StreamController<dynamic>.broadcast();
    final pairClrCtrl = StreamController<dynamic>.broadcast();
    addTearDown(() async {
      await statusCtrl.close();
      await pairReqCtrl.close();
      await pairClrCtrl.close();
    });

    final fakeApi = _FakeProxyAuthApi(
      localStatus: const LocalProxyStatusView(
        configured: false,
        enabled: false,
        connected: false,
        proxyUrl: '',
        nodeId: '',
        nodeName: '',
        ownerEmail: '',
      ),
    );

    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: ThemeData.dark().copyWith(
            extensions: const [AppStatusColors.dark],
          ),
          home: Scaffold(
            body: ProxyAccessSection(
              serverAddress: 'localhost:8787',
              api: fakeApi,
              proxyStatusStream: statusCtrl.stream,
              pairingRequestStream: pairReqCtrl.stream,
              pairingClearedStream: pairClrCtrl.stream,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Đăng nhập Google để gắn máy này'), findsOneWidget);

    // Server phát sự kiện Socket.IO `proxy:status` ngay sau khi user bấm xác nhận TOTP trên trình duyệt
    fakeApi.localStatus = const LocalProxyStatusView(
      configured: true,
      enabled: true,
      connected: false,
      proxyUrl: 'https://agents.muop.vn/proxy',
      nodeId: 'node-99',
      nodeName: 'ASRock-X99',
      ownerEmail: 'johndylan1995@gmail.com',
    );
    statusCtrl.add({
      'ok': true,
      'event': 'login_approved',
      'error': '',
      'pendingLogin': null,
      'status': {
        'configured': true,
        'enabled': true,
        'connected': false,
        'proxyUrl': 'https://agents.muop.vn/proxy',
        'nodeId': 'node-99',
        'nodeName': 'ASRock-X99',
        'ownerEmail': 'johndylan1995@gmail.com',
      },
    });
    await tester.pumpAndSettle();

    expect(
      find.text('Đăng nhập Google + TOTP thành công! Đang kích hoạt Reverse Tunnel…'),
      findsOneWidget,
    );
    expect(find.text('Trạng thái tunnel: Chưa kết nối'), findsOneWidget);

    // Tiếp theo tunnel WSS+Yamux nối xong -> phát `tunnel_connected`
    fakeApi.localStatus = const LocalProxyStatusView(
      configured: true,
      enabled: true,
      connected: true,
      proxyUrl: 'https://agents.muop.vn/proxy',
      nodeId: 'node-99',
      nodeName: 'ASRock-X99',
      ownerEmail: 'johndylan1995@gmail.com',
    );
    statusCtrl.add({
      'ok': true,
      'event': 'tunnel_connected',
      'error': '',
      'pendingLogin': null,
      'status': {
        'configured': true,
        'enabled': true,
        'connected': true,
        'proxyUrl': 'https://agents.muop.vn/proxy',
        'nodeId': 'node-99',
        'nodeName': 'ASRock-X99',
        'ownerEmail': 'johndylan1995@gmail.com',
      },
    });
    await tester.pumpAndSettle();

    expect(
      find.text('Reverse Tunnel tới Proxy đã kết nối thành công!'),
      findsOneWidget,
    );
    expect(find.text('Trạng thái tunnel: Đang kết nối'), findsOneWidget);
  });

  testWidgets('ProxyGlobalBanner hiện mã 6 số OTP real-time qua Socket.IO và ẩn khi cleared', (
    tester,
  ) async {
    final pairReqCtrl = StreamController<dynamic>.broadcast();
    final pairClrCtrl = StreamController<dynamic>.broadcast();
    final authEvCtrl = StreamController<ProxyAuthEvent>.broadcast();
    addTearDown(() async {
      await pairReqCtrl.close();
      await pairClrCtrl.close();
      await authEvCtrl.close();
    });

    var openedSettings = false;
    final fakeApi = _FakeProxyAuthApi();

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark().copyWith(
          extensions: const [AppStatusColors.dark],
        ),
        home: Scaffold(
          body: ProxyGlobalBanner(
            serverAddress: 'localhost:8787',
            api: fakeApi,
            pairingRequestStream: pairReqCtrl.stream,
            pairingClearedStream: pairClrCtrl.stream,
            authEventsStream: authEvCtrl.stream,
            onOpenProxySettings: () => openedSettings = true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('739104'), findsNothing);

    pairReqCtrl.add({
      'challengeId': 'ch-live',
      'otpCode': '739104',
      'deviceId': 'dev-phone',
      'deviceName': 'Pixel 9',
      'platform': 'android',
      'email': 'johndylan1995@gmail.com',
      'actorIp': '1.2.3.4',
      'remainingSecs': 179,
    });
    await tester.pumpAndSettle();
    expect(find.text('739104'), findsOneWidget);
    expect(find.textContaining('Còn 2:59'), findsOneWidget);

    // Sau 2 giây, đồng hồ đếm ngược tự giảm xuống 2:57
    await tester.pump(const Duration(seconds: 2));
    expect(find.textContaining('Còn 2:57'), findsOneWidget);

    pairClrCtrl.add({'reason': 'paired'});
    await tester.pumpAndSettle();
    expect(find.text('739104'), findsNothing);

    authEvCtrl.add(
      const ProxyAuthEvent(
        originKey: 'https://agents.muop.vn',
        code: 'LOCAL_PAIRING_REQUIRED',
        message: 'Cần ghép cặp 6 số OTP trên máy chủ local',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Mở cài đặt Máy chủ'), findsOneWidget);
    await tester.tap(find.text('Mở cài đặt Máy chủ'));
    await tester.pumpAndSettle();
    expect(openedSettings, isTrue);
  });

  group('Thu hồi thiết bị trên máy chủ local -> ghép cặp lại bằng OTP', () {
    const origin = 'https://agents.muop.vn';
    const proxyBase = 'https://agents.muop.vn/proxy';

    ProxySessionRecord phoneSession({
      Map<String, String> edges = const {'node-1': 'mpet_1', 'node-2': 'mpet_2'},
    }) =>
        ProxySessionRecord(
          originKey: origin,
          proxyBaseUrl: proxyBase,
          deviceId: 'dev-phone',
          accessToken: 'mpat_phone',
          refreshToken: 'mprt_phone',
          userId: 'u-phone',
          email: 'phone@gmail.com',
          displayName: 'Phone',
          role: 'owner',
          canAttachNode: true,
          maxNodes: 3,
          selectedNodeId: 'node-1',
          edgeTokensByNode: edges,
          nodeNamesByNode: const {'node-1': 'ASRock-X99-Server'},
        );

    // Các lời gọi lưu trạng thái đều là microtask (bộ nhớ), chờ vài vòng là đủ
    Future<void> settle() async {
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    test('403 EDGE_TOKEN_MISMATCH bỏ Edge_Token của node đang chọn, giữ token của node khác', () async {
      final session = ProxyAuthSession.instance;
      await session.saveSession(phoneSession());
      final events = <ProxyAuthEvent>[];
      final sub = session.events.listen(events.add);

      session.inspectPairingError(
        Uri.parse('$proxyBase/api/sessions'),
        403,
        jsonEncode({'code': 'EDGE_TOKEN_MISMATCH', 'error': 'Edge token không khớp'}),
      );
      await settle();

      final after = await session.sessionByAccountKey(phoneSession().accountKey);
      expect(after!.edgeTokensByNode, {'node-2': 'mpet_2'});
      expect(events.single.code, 'EDGE_TOKEN_MISMATCH');
      expect(events.single.nodeId, 'node-1');
      await sub.cancel();
    });

    test('403 LOCAL_PAIRING_REQUIRED cũng bỏ Edge_Token của node đang chọn', () async {
      final session = ProxyAuthSession.instance;
      await session.saveSession(phoneSession());

      session.inspectPairingError(
        Uri.parse('$proxyBase/api/sessions'),
        403,
        jsonEncode({'code': 'LOCAL_PAIRING_REQUIRED', 'error': 'Thiết bị chưa được xác nhận'}),
      );
      await settle();

      final after = await session.sessionByAccountKey(phoneSession().accountKey);
      expect(after!.edgeTokensByNode.containsKey('node-1'), isFalse);
      expect(after.edgeTokensByNode['node-2'], 'mpet_2');
    });

    test('INVALID_LOCAL_SIGNATURE chỉ phát cảnh báo, không bỏ token', () async {
      final session = ProxyAuthSession.instance;
      await session.saveSession(phoneSession());

      session.inspectPairingError(
        Uri.parse('$proxyBase/api/sessions'),
        403,
        jsonEncode({'code': 'INVALID_LOCAL_SIGNATURE', 'error': 'Chữ ký không hợp lệ'}),
      );
      await settle();

      final after = await session.sessionByAccountKey(phoneSession().accountKey);
      expect(after!.edgeTokensByNode, {'node-1': 'mpet_1', 'node-2': 'mpet_2'});
    });

    test('sự kiện thu hồi khớp deviceId + nodeId: bỏ đúng token, báo banner và phát sessionChanges', () async {
      final session = ProxyAuthSession.instance;
      await session.saveSession(phoneSession());
      await session.saveSession(
        const ProxySessionRecord(
          originKey: origin,
          proxyBaseUrl: proxyBase,
          deviceId: 'dev-tablet',
          accessToken: 'mpat_tab',
          refreshToken: 'mprt_tab',
          userId: 'u-tablet',
          email: 'tablet@gmail.com',
          displayName: 'Tablet',
          role: 'owner',
          canAttachNode: true,
          maxNodes: 3,
          selectedNodeId: 'node-1',
          edgeTokensByNode: {'node-1': 'mpet_tablet'},
        ),
        setActive: false,
      );
      final events = <ProxyAuthEvent>[];
      final sub = session.events.listen(events.add);
      var changes = 0;
      final changesSub = session.sessionChanges.listen((_) => changes++);

      await session.handleDeviceRevoked({
        'revokedDeviceId': 'dev-phone',
        'nodeId': 'node-1',
      });
      await settle();

      final phone = await session.sessionByAccountKey(phoneSession().accountKey);
      expect(phone!.edgeTokensByNode, {'node-2': 'mpet_2'});
      final tablet = await session.sessionByAccountKey('$origin|u-tablet');
      // Thiết bị khác của cùng máy chủ không bị ảnh hưởng
      expect(tablet!.edgeTokensByNode, {'node-1': 'mpet_tablet'});
      expect(events.single.code, 'LOCAL_PAIRING_REQUIRED');
      expect(events.single.nodeId, 'node-1');
      expect(changes, greaterThanOrEqualTo(1));

      await sub.cancel();
      await changesSub.cancel();
    });

    test('sự kiện thu hồi bị bỏ qua khi thiếu nodeId hoặc deviceId không khớp', () async {
      final session = ProxyAuthSession.instance;
      await session.saveSession(phoneSession());

      await session.handleDeviceRevoked({'revokedDeviceId': 'dev-phone'});
      await session.handleDeviceRevoked({
        'revokedDeviceId': 'dev-khac',
        'nodeId': 'node-1',
      });
      await settle();

      final after = await session.sessionByAccountKey(phoneSession().accountKey);
      expect(after!.edgeTokensByNode, {'node-1': 'mpet_1', 'node-2': 'mpet_2'});
    });

    testWidgets('ServerConfigSection hiện lại nút "Nhập OTP" ngay khi thiết bị bị thu hồi', (tester) async {
      final phone = phoneSession(edges: const {'node-1': 'mpet_1'});
      await ProxyAuthSession.instance.saveSession(phone);
      final fakeApi = _FakeProxyAuthApi(
        nodesByAccount: {
          phone.accountKey: const [
            ProxyNodeItem(
              nodeId: 'node-1',
              name: 'ASRock-X99-Server',
              hostname: 'asrock-x99',
              role: 'owner',
              online: true,
              allowDangerControl: true,
            ),
          ],
        },
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: ThemeData.dark().copyWith(
              extensions: const [AppStatusColors.dark],
            ),
            home: Scaffold(
              body: ServerConfigSection(
                proxyApi: fakeApi,
                connectionRepo: _FakeConnectionRepository(),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('phone@gmail.com'),
        200,
        scrollable: find.byType(Scrollable).first,
      );

      // Đang ghép cặp: không có nút "Nhập OTP"
      expect(find.text('Nhập OTP'), findsNothing);

      // Máy chủ local thu hồi thiết bị (sự kiện socket local-auth:devices-updated)
      await ProxyAuthSession.instance.handleDeviceRevoked({
        'revokedDeviceId': 'dev-phone',
        'nodeId': 'node-1',
      });
      await tester.pumpAndSettle();

      expect(find.text('Nhập OTP'), findsOneWidget);
      expect(find.textContaining('Nhập OTP local'), findsOneWidget);
    });

    testWidgets('ProxyGlobalBanner báo cần ghép cặp lại khi nhận sự kiện thu hồi qua socket', (tester) async {
      final devicesCtrl = StreamController<dynamic>.broadcast();
      final pairReqCtrl = StreamController<dynamic>.broadcast();
      final pairClrCtrl = StreamController<dynamic>.broadcast();
      addTearDown(() async {
        await devicesCtrl.close();
        await pairReqCtrl.close();
        await pairClrCtrl.close();
      });
      await ProxyAuthSession.instance.saveSession(phoneSession());

      var openedSettings = false;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark().copyWith(
            extensions: const [AppStatusColors.dark],
          ),
          home: Scaffold(
            body: ProxyGlobalBanner(
              serverAddress: 'localhost:8787',
              api: _FakeProxyAuthApi(),
              pairingRequestStream: pairReqCtrl.stream,
              pairingClearedStream: pairClrCtrl.stream,
              devicesUpdatedStream: devicesCtrl.stream,
              onOpenProxySettings: () => openedSettings = true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Thiết bị đã bị thu hồi'), findsNothing);

      devicesCtrl.add({'revokedDeviceId': 'dev-phone', 'nodeId': 'node-1'});
      await tester.pumpAndSettle();

      expect(find.textContaining('Thiết bị đã bị thu hồi'), findsOneWidget);
      await tester.tap(find.text('Mở cài đặt Máy chủ'));
      await tester.pumpAndSettle();
      expect(openedSettings, isTrue);
    });
  });
}
