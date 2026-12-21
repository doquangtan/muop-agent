import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/storage/secure_credential_store.dart';

/// Thông tin một máy chủ local (`node`) trả về từ `GET /proxy/v1/nodes`.
class ProxyNodeItem {
  const ProxyNodeItem({
    required this.nodeId,
    required this.name,
    required this.hostname,
    required this.role,
    required this.online,
    required this.allowDangerControl,
    this.ownerEmail = '',
  });

  final String nodeId;
  final String name;
  final String hostname;
  final String role;
  final bool online;
  final bool allowDangerControl;
  final String ownerEmail;

  factory ProxyNodeItem.fromJson(Map<String, dynamic> m) => ProxyNodeItem(
        nodeId: '${m['nodeId'] ?? ''}',
        name: '${m['name'] ?? ''}',
        hostname: '${m['hostname'] ?? ''}',
        role: '${m['role'] ?? 'owner'}',
        online: m['online'] == true,
        allowDangerControl: m['allowDangerControl'] == true,
        ownerEmail: '${m['ownerEmail'] ?? ''}',
      );
}

/// Phiên đăng nhập Proxy lưu riêng theo từng tài khoản Google trên từng origin (`originKey|userId`).
class ProxySessionRecord {
  const ProxySessionRecord({
    required this.originKey,
    required this.proxyBaseUrl,
    required this.deviceId,
    required this.accessToken,
    required this.refreshToken,
    required this.userId,
    required this.email,
    required this.displayName,
    required this.role,
    required this.canAttachNode,
    required this.maxNodes,
    required this.selectedNodeId,
    required this.edgeTokensByNode,
    this.nodeNamesByNode = const {},
  });

  final String originKey;
  final String proxyBaseUrl;
  final String deviceId;
  final String accessToken;
  final String refreshToken;
  final String userId;
  final String email;
  final String displayName;
  final String role;
  final bool canAttachNode;
  final int maxNodes;
  final String selectedNodeId;
  final Map<String, String> edgeTokensByNode;
  final Map<String, String> nodeNamesByNode;

  /// Khóa duy nhất phân biệt nhiều tài khoản Google cùng dùng chung 1 Proxy (`originKey|userId`).
  String get accountKey =>
      userId.trim().isNotEmpty ? '$originKey|${userId.trim()}' : originKey;

  bool get isSuperAdmin => role == 'super_admin';
  String? get selectedEdgeToken =>
      selectedNodeId.isEmpty ? null : edgeTokensByNode[selectedNodeId];
  String get selectedNodeName =>
      selectedNodeId.isEmpty ? '' : (nodeNamesByNode[selectedNodeId] ?? '');

  ProxySessionRecord copyWith({
    String? accessToken,
    String? refreshToken,
    String? email,
    String? displayName,
    String? role,
    bool? canAttachNode,
    int? maxNodes,
    String? selectedNodeId,
    Map<String, String>? edgeTokensByNode,
    Map<String, String>? nodeNamesByNode,
  }) =>
      ProxySessionRecord(
        originKey: originKey,
        proxyBaseUrl: proxyBaseUrl,
        deviceId: deviceId,
        accessToken: accessToken ?? this.accessToken,
        refreshToken: refreshToken ?? this.refreshToken,
        userId: userId,
        email: email ?? this.email,
        displayName: displayName ?? this.displayName,
        role: role ?? this.role,
        canAttachNode: canAttachNode ?? this.canAttachNode,
        maxNodes: maxNodes ?? this.maxNodes,
        selectedNodeId: selectedNodeId ?? this.selectedNodeId,
        edgeTokensByNode: edgeTokensByNode ?? this.edgeTokensByNode,
        nodeNamesByNode: nodeNamesByNode ?? this.nodeNamesByNode,
      );

  Map<String, dynamic> toJson() => {
        'originKey': originKey,
        'proxyBaseUrl': proxyBaseUrl,
        'deviceId': deviceId,
        'accessToken': accessToken,
        'refreshToken': refreshToken,
        'userId': userId,
        'email': email,
        'displayName': displayName,
        'role': role,
        'canAttachNode': canAttachNode,
        'maxNodes': maxNodes,
        'selectedNodeId': selectedNodeId,
        'edgeTokensByNode': edgeTokensByNode,
        'nodeNamesByNode': nodeNamesByNode,
      };

  factory ProxySessionRecord.fromJson(Map<String, dynamic> m) {
    final rawMap = m['edgeTokensByNode'];
    final edges = <String, String>{};
    if (rawMap is Map) {
      rawMap.forEach((k, v) {
        if ('$k'.isNotEmpty && '$v'.isNotEmpty) edges['$k'] = '$v';
      });
    }
    final rawNames = m['nodeNamesByNode'];
    final names = <String, String>{};
    if (rawNames is Map) {
      rawNames.forEach((k, v) {
        if ('$k'.isNotEmpty && '$v'.isNotEmpty) names['$k'] = '$v';
      });
    }
    return ProxySessionRecord(
      originKey: '${m['originKey'] ?? ''}',
      proxyBaseUrl: '${m['proxyBaseUrl'] ?? ''}',
      deviceId: '${m['deviceId'] ?? ''}',
      accessToken: '${m['accessToken'] ?? ''}',
      refreshToken: '${m['refreshToken'] ?? ''}',
      userId: '${m['userId'] ?? ''}',
      email: '${m['email'] ?? ''}',
      displayName: '${m['displayName'] ?? ''}',
      role: '${m['role'] ?? 'user'}',
      canAttachNode: m['canAttachNode'] == true,
      maxNodes: (m['maxNodes'] as num?)?.toInt() ?? 0,
      selectedNodeId: '${m['selectedNodeId'] ?? ''}',
      edgeTokensByNode: edges,
      nodeNamesByNode: names,
    );
  }
}

/// Sự kiện bảo mật phát cho UI (cần đăng nhập lại, hoặc cần nhập 6 số OTP từ máy local).
class ProxyAuthEvent {
  const ProxyAuthEvent({
    required this.originKey,
    required this.code,
    required this.message,
    this.nodeId = '',
  });

  final String originKey;
  final String code; // AUTH_REQUIRED | LOCAL_PAIRING_REQUIRED | EDGE_TOKEN_MISMATCH
  final String message;
  final String nodeId;
}

class PkcePair {
  const PkcePair({required this.verifier, required this.challenge});
  final String verifier;
  final String challenge;
}

/// Quản lý tập trung phiên đăng nhập Proxy, `Edge_Token` theo từng node, cặp khóa Ed25519
/// và chữ ký Lớp 4 (`X-Muop-Local-Sig`) cho toàn bộ 6 điểm gọi mạng của Flutter Native App.
class ProxyAuthSession {
  ProxyAuthSession._();
  static final ProxyAuthSession instance = ProxyAuthSession._();

  static final Ed25519 _ed25519 = Ed25519();
  static final Sha256 _sha256 = Sha256();

  bool _loaded = false;
  String _osDeviceId = '';
  List<int> _ed25519Seed = const [];
  String _ed25519PublicKeyB64 = '';
  final Map<String, ProxySessionRecord> _sessions = {};
  final Map<String, String> _activeAccountByOrigin = {};
  final Map<String, Future<bool>> _inFlightRefresh = {};
  final StreamController<ProxyAuthEvent> _eventController =
      StreamController<ProxyAuthEvent>.broadcast();
  // Phát khi danh sách phiên/Edge_Token đổi (ví dụ bị thu hồi), để màn Cài đặt tải lại trạng thái
  final StreamController<void> _sessionChangesController =
      StreamController<void>.broadcast();

  Stream<ProxyAuthEvent> get events => _eventController.stream;
  Stream<void> get sessionChanges => _sessionChangesController.stream;

  Future<void> ensureLoaded() async {
    if (_loaded) return;
    final vault = await SecureCredentialStore.readVault();
    _osDeviceId = '${vault['osDeviceId'] ?? ''}'.trim();
    final seedB64 = '${vault['ed25519Seed'] ?? ''}'.trim();
    var dirty = false;

    if (_osDeviceId.isEmpty) {
      _osDeviceId = await _resolveOrGenerateOsDeviceId();
      dirty = true;
    }

    if (seedB64.isNotEmpty) {
      try {
        final decoded = base64Url.decode(base64Url.normalize(seedB64));
        if (decoded.length == 32) {
          _ed25519Seed = decoded;
        }
      } catch (_) {}
    }
    if (_ed25519Seed.length != 32) {
      final rng = Random.secure();
      _ed25519Seed = List<int>.generate(32, (_) => rng.nextInt(256));
      dirty = true;
    }
    final kp = await _ed25519.newKeyPairFromSeed(_ed25519Seed);
    final pub = await kp.extractPublicKey();
    _ed25519PublicKeyB64 = _b64UrlNoPad(pub.bytes);

    final rawActive = vault['activeAccountByOrigin'];
    if (rawActive is Map) {
      rawActive.forEach((k, v) {
        final ok = '$k'.trim();
        final ak = '$v'.trim();
        if (ok.isNotEmpty && ak.isNotEmpty) {
          _activeAccountByOrigin[ok] = ak;
        }
      });
    }

    final rawSessions = vault['sessions'];
    if (rawSessions is Map) {
      rawSessions.forEach((key, val) {
        if (val is Map<String, dynamic>) {
          final rec = ProxySessionRecord.fromJson(val);
          if (rec.originKey.isNotEmpty && rec.accessToken.isNotEmpty) {
            _sessions[rec.accountKey] = rec;
          }
        } else if (val is Map) {
          final rec = ProxySessionRecord.fromJson(
            Map<String, dynamic>.from(val),
          );
          if (rec.originKey.isNotEmpty && rec.accessToken.isNotEmpty) {
            _sessions[rec.accountKey] = rec;
          }
        }
      });
    }
    _reconcileActiveAccounts();
    _loaded = true;
    if (dirty) await _persist();
  }

  void _reconcileActiveAccounts() {
    _activeAccountByOrigin.removeWhere((_, ak) => !_sessions.containsKey(ak));
    for (final rec in _sessions.values) {
      _activeAccountByOrigin.putIfAbsent(rec.originKey, () => rec.accountKey);
    }
  }

  ProxySessionRecord? _resolveSession({
    String? originKey,
    String? accountKey,
  }) {
    if (accountKey != null && accountKey.isNotEmpty) {
      return _sessions[accountKey];
    }
    if (originKey == null || originKey.isEmpty) return null;
    final activeKey = _activeAccountByOrigin[originKey];
    if (activeKey != null) {
      final found = _sessions[activeKey];
      if (found != null) return found;
    }
    for (final rec in _sessions.values) {
      if (rec.originKey == originKey) return rec;
    }
    return null;
  }

  @visibleForTesting
  void resetForTest() {
    _loaded = false;
    _osDeviceId = '';
    _ed25519Seed = const [];
    _ed25519PublicKeyB64 = '';
    _sessions.clear();
    _activeAccountByOrigin.clear();
    _inFlightRefresh.clear();
  }

  Future<String> getOsDeviceId() async {
    await ensureLoaded();
    return _osDeviceId;
  }

  Future<String> getEd25519PublicKeyB64() async {
    await ensureLoaded();
    return _ed25519PublicKeyB64;
  }

  Future<ProxySessionRecord?> sessionForAddress(
    String address, {
    String? accountKey,
  }) async {
    await ensureLoaded();
    if (accountKey != null && accountKey.isNotEmpty) {
      return _sessions[accountKey];
    }
    final uri = Uri.tryParse(normalizeBaseUrl(address));
    if (uri == null) return null;
    return _resolveSession(originKey: originKeyOf(uri));
  }

  ProxySessionRecord? sessionForUriSync(Uri uri, {String? accountKey}) =>
      _resolveSession(originKey: originKeyOf(uri), accountKey: accountKey);

  Future<ProxySessionRecord?> sessionByAccountKey(String accountKey) async {
    await ensureLoaded();
    return _sessions[accountKey];
  }

  Future<List<ProxySessionRecord>> allSessions() async {
    await ensureLoaded();
    return List<ProxySessionRecord>.unmodifiable(_sessions.values);
  }

  Future<List<ProxySessionRecord>> sessionsForAddress(String address) async {
    await ensureLoaded();
    final uri = Uri.tryParse(normalizeBaseUrl(address));
    if (uri == null) return const [];
    final origin = originKeyOf(uri);
    return List<ProxySessionRecord>.unmodifiable(
      _sessions.values.where((s) => s.originKey == origin),
    );
  }

  Future<Map<String, String>> activeAccountKeysByOrigin() async {
    await ensureLoaded();
    return Map<String, String>.unmodifiable(_activeAccountByOrigin);
  }

  String? activeAccountKeyForOriginSync(String originKey) =>
      _activeAccountByOrigin[originKey];

  Future<void> saveSession(
    ProxySessionRecord session, {
    bool setActive = true,
  }) async {
    await ensureLoaded();
    final existing = _sessions[session.accountKey];
    var merged = session;
    if (existing != null) {
      final mergedNames = Map<String, String>.from(existing.nodeNamesByNode)
        ..addAll(session.nodeNamesByNode);
      final mergedEdges = existing.deviceId == session.deviceId
          ? (Map<String, String>.from(existing.edgeTokensByNode)
            ..addAll(session.edgeTokensByNode))
          : session.edgeTokensByNode;
      merged = session.copyWith(
        edgeTokensByNode: mergedEdges,
        nodeNamesByNode: mergedNames,
      );
    }
    _sessions[merged.accountKey] = merged;
    if (setActive || !_activeAccountByOrigin.containsKey(merged.originKey)) {
      _activeAccountByOrigin[merged.originKey] = merged.accountKey;
    }
    await _persist();
  }

  Future<void> setActiveAccount(String accountKey) async {
    await ensureLoaded();
    final rec = _sessions[accountKey];
    if (rec == null) return;
    _activeAccountByOrigin[rec.originKey] = rec.accountKey;
    await _persist();
  }

  Future<void> selectNode(
    String address,
    String nodeId, {
    String? nodeName,
    String? accountKey,
    bool activateAccount = true,
  }) async {
    final cur = await sessionForAddress(address, accountKey: accountKey);
    if (cur == null) return;
    final nextNames = Map<String, String>.from(cur.nodeNamesByNode);
    if (nodeName != null && nodeName.trim().isNotEmpty) {
      nextNames[nodeId] = nodeName.trim();
    }
    _sessions[cur.accountKey] = cur.copyWith(
      selectedNodeId: nodeId,
      nodeNamesByNode: nextNames,
    );
    if (activateAccount) {
      _activeAccountByOrigin[cur.originKey] = cur.accountKey;
    }
    await _persist();
  }

  Future<void> updateNodeNames(
    String address,
    Map<String, String> names, {
    String? accountKey,
  }) async {
    final cur = await sessionForAddress(address, accountKey: accountKey);
    if (cur == null || names.isEmpty) return;
    final nextNames = Map<String, String>.from(cur.nodeNamesByNode)
      ..addAll(names);
    _sessions[cur.accountKey] = cur.copyWith(nodeNamesByNode: nextNames);
    await _persist();
  }

  Future<void> saveEdgeToken(
    String address,
    String nodeId,
    String edgeToken, {
    String? nodeName,
    String? accountKey,
  }) async {
    final cur = await sessionForAddress(address, accountKey: accountKey);
    if (cur == null) return;
    final nextMap = Map<String, String>.from(cur.edgeTokensByNode)
      ..[nodeId] = edgeToken;
    final nextNames = Map<String, String>.from(cur.nodeNamesByNode);
    if (nodeName != null && nodeName.trim().isNotEmpty) {
      nextNames[nodeId] = nodeName.trim();
    }
    _sessions[cur.accountKey] = cur.copyWith(
      selectedNodeId: nodeId,
      edgeTokensByNode: nextMap,
      nodeNamesByNode: nextNames,
    );
    _activeAccountByOrigin[cur.originKey] = cur.accountKey;
    await _persist();
  }

  Future<void> clearSession(String address, {String? accountKey}) async {
    await ensureLoaded();
    final target = await sessionForAddress(address, accountKey: accountKey);
    if (target == null) return;
    _sessions.remove(target.accountKey);
    if (_activeAccountByOrigin[target.originKey] == target.accountKey) {
      _activeAccountByOrigin.remove(target.originKey);
      _reconcileActiveAccounts();
    }
    await _persist();
  }

  /// Sinh cặp PKCE S256 (`verifier` 64 ký tự + `challenge = base64url(SHA256(verifier))`)
  static Future<PkcePair> generatePkcePair() async {
    final rng = Random.secure();
    final bytes = List<int>.generate(48, (_) => rng.nextInt(256));
    final verifier = _b64UrlNoPad(bytes);
    final hash = await _sha256.hash(utf8.encode(verifier));
    return PkcePair(verifier: verifier, challenge: _b64UrlNoPad(hash.bytes));
  }

  /// Ký bằng chứng sở hữu Private Key Ed25519 (Proof-of-Possession) khi xác nhận 6 số OTP local:
  /// `Ed25519_Sign(challengeId + "\n" + otpCode + "\n" + ed25519PubkeyB64)`
  Future<String> signLocalOtpProof(String challengeId, String otpCode) async {
    await ensureLoaded();
    final cleanOtp = otpCode.replaceAll(RegExp(r'\D'), '');
    final msg = '$challengeId\n$cleanOtp\n$_ed25519PublicKeyB64';
    final kp = await _ed25519.newKeyPairFromSeed(_ed25519Seed);
    final sig = await _ed25519.sign(utf8.encode(msg), keyPair: kp);
    return _b64UrlNoPad(sig.bytes);
  }

  /// Tạo đủ 6 header bảo mật cho mọi request REST, Stream, Image và WebSocket Upgrade tới Proxy:
  /// - `Authorization: Bearer <accessToken>`
  /// - `X-Muop-Node: <selectedNodeId>`
  /// - `X-Muop-Edge-Token: <edgeToken>` (tầng băm 2 tại Proxy)
  /// - `X-Muop-Local-Device`, `X-Muop-Local-Ts`, `X-Muop-Local-Nonce`, `X-Muop-Local-Sig` (Ed25519 Lớp 4 kèm SHA256(body))
  /// Trả `{}` nếu địa chỉ không phải Proxy (kết nối LAN trực tiếp giữ nguyên không ảnh hưởng!).
  Future<Map<String, String>> signedHeadersFor(
    String method,
    Uri uri, {
    Uint8List? bodyBytes,
    bool isWebSocket = false,
    String? accountKey,
  }) async {
    await ensureLoaded();
    final session = _resolveSession(
      originKey: originKeyOf(uri),
      accountKey: accountKey,
    );
    if (session == null) return const {};

    // Tuyến điều khiển Proxy (`/proxy/v1/*` hoặc `<basePath>/v1/*`) chỉ cần Bearer token
    final bp = basePathOf(session.proxyBaseUrl);
    final controlPrefix = bp.isEmpty ? '/proxy/v1/' : '$bp/v1/';
    if (uri.path.startsWith('/proxy/v1/') || uri.path.startsWith(controlPrefix)) {
      return {'authorization': 'Bearer ${session.accessToken}'};
    }

    final headers = <String, String>{
      'authorization': 'Bearer ${session.accessToken}',
    };
    final nodeId = session.selectedNodeId;
    if (nodeId.isEmpty) return headers;
    headers['x-muop-node'] = nodeId;

    // Cắt tiền tố `/proxy` (nếu có) để khớp chính xác path mà máy local nhận qua Yamux
    final localPath = localPathOfProxyUri(uri, session.proxyBaseUrl);
    final isPairingRoute = localPath == '/api/local-auth/status' ||
        localPath == '/api/local-auth/challenge' ||
        localPath == '/api/local-auth/verify';
    if (isPairingRoute) {
      return headers;
    }

    final edgeToken = session.edgeTokensByNode[nodeId];
    if (edgeToken != null && edgeToken.isNotEmpty) {
      headers['x-muop-edge-token'] = edgeToken;
    }

    final ts = (DateTime.now().millisecondsSinceEpoch ~/ 1000).toString();
    final nonce = _randomHex(16);
    final bodyHash = isWebSocket
        ? _emptySha256Hex
        : _bytesToHex((await _sha256.hash(bodyBytes ?? const <int>[])).bytes);
    final pathAndQuery =
        uri.hasQuery ? '$localPath?${uri.query}' : localPath;
    final payload =
        '$nodeId\n$ts\n$nonce\n${method.toUpperCase()}\n$pathAndQuery\n$bodyHash';

    final kp = await _ed25519.newKeyPairFromSeed(_ed25519Seed);
    final sig = await _ed25519.sign(utf8.encode(payload), keyPair: kp);
    headers['x-muop-local-device'] = session.deviceId;
    headers['x-muop-local-ts'] = ts;
    headers['x-muop-local-nonce'] = nonce;
    headers['x-muop-local-sig'] = _b64UrlNoPad(sig.bytes);
    return headers;
  }

  /// Làm mới Access Token 1 luồng duy nhất (single-flight lock) theo từng tài khoản để tránh Reuse Detection.
  Future<bool> refreshAccessToken(Uri uri, {String? accountKey}) async {
    await ensureLoaded();
    final session = _resolveSession(
      originKey: originKeyOf(uri),
      accountKey: accountKey,
    );
    if (session == null) return false;
    final key = session.accountKey;
    final existing = _inFlightRefresh[key];
    if (existing != null) return existing;

    final completer = _doRefresh(key);
    _inFlightRefresh[key] = completer;
    try {
      return await completer;
    } finally {
      _inFlightRefresh.remove(key);
    }
  }

  Future<bool> _doRefresh(String accountKey) async {
    final session = _sessions[accountKey];
    if (session == null || session.refreshToken.isEmpty) return false;
    try {
      final resp = await http
          .post(
            proxyControlUri(session.proxyBaseUrl, '/auth/refresh'),
            headers: {'content-type': 'application/json; charset=utf-8'},
            body: jsonEncode({'refreshToken': session.refreshToken}),
          )
          .timeout(const Duration(seconds: 12));
      final body = jsonDecode(utf8.decode(resp.bodyBytes));
      if (resp.statusCode == 200 && body is Map && body['ok'] == true) {
        final newAt = '${body['accessToken'] ?? ''}'.trim();
        final newRt = '${body['refreshToken'] ?? ''}'.trim();
        if (newAt.isNotEmpty && newRt.isNotEmpty) {
          _sessions[accountKey] = session.copyWith(
            accessToken: newAt,
            refreshToken: newRt,
          );
          await _persist();
          return true;
        }
      }
      // Refresh thất bại (hết hạn hoặc TOKEN_REUSE_REVOKED) -> xóa riêng tài khoản này & yêu cầu đăng nhập lại
      _sessions.remove(accountKey);
      if (_activeAccountByOrigin[session.originKey] == accountKey) {
        _activeAccountByOrigin.remove(session.originKey);
        _reconcileActiveAccounts();
      }
      await _persist();
      emitAuthEvent(
        ProxyAuthEvent(
          originKey: session.originKey,
          code: 'AUTH_REQUIRED',
          message:
              'Phiên đăng nhập Proxy (${session.email}) đã hết hạn, vui lòng đăng nhập lại',
        ),
      );
      return false;
    } catch (_) {
      return false;
    }
  }

  void emitAuthEvent(ProxyAuthEvent event) {
    if (!_eventController.isClosed) _eventController.add(event);
  }

  /// Bỏ Edge_Token của [nodeId] trong phiên [accountKey], vì máy chủ local đã thu hồi thiết bị trên node đó.
  /// Sau khi bỏ token, màn Cài đặt hiện lại nút "Nhập OTP" để ghép cặp lại. Trả về `true` nếu có token bị bỏ.
  Future<bool> forgetEdgeToken(String accountKey, String nodeId) async {
    await ensureLoaded();
    final cur = _sessions[accountKey];
    if (cur == null || nodeId.isEmpty) return false;
    if (!cur.edgeTokensByNode.containsKey(nodeId)) return false;
    final nextMap = Map<String, String>.from(cur.edgeTokensByNode)..remove(nodeId);
    _sessions[accountKey] = cur.copyWith(edgeTokensByNode: nextMap);
    await _persist();
    if (!_sessionChangesController.isClosed) _sessionChangesController.add(null);
    return true;
  }

  /// Xử lý sự kiện `local-auth:devices-updated` (`{revokedDeviceId, nodeId}`) từ máy chủ local.
  /// Nếu thiết bị này là thiết bị vừa bị thu hồi thì bỏ Edge_Token của node đó và báo banner yêu cầu OTP.
  Future<void> handleDeviceRevoked(Map<String, dynamic> data) async {
    final revokedDeviceId = '${data['revokedDeviceId'] ?? ''}'.trim();
    final nodeId = '${data['nodeId'] ?? ''}'.trim();
    if (revokedDeviceId.isEmpty || nodeId.isEmpty) return;
    await ensureLoaded();
    final targets = _sessions.values
        .where((s) => s.deviceId == revokedDeviceId && s.edgeTokensByNode.containsKey(nodeId))
        .toList();
    for (final s in targets) {
      await forgetEdgeToken(s.accountKey, nodeId);
      emitAuthEvent(
        ProxyAuthEvent(
          originKey: s.originKey,
          code: 'LOCAL_PAIRING_REQUIRED',
          message:
              'Thiết bị đã bị thu hồi trên máy chủ local. Nhập lại mã 6 số OTP để ghép cặp lại.',
          nodeId: nodeId,
        ),
      );
    }
  }

  /// Kiểm tra phản hồi HTTP 403 từ Proxy/Local để phát `ProxyAuthEvent` cho banner toàn app.
  /// `EDGE_TOKEN_MISMATCH` (Proxy đã hủy khóa của thiết bị) và `LOCAL_PAIRING_REQUIRED` (máy local
  /// không còn thiết bị này trong danh sách tin cậy) nghĩa là Edge_Token của node đang chọn đã vô hiệu:
  /// bỏ token đó để thiết bị phải ghép cặp lại bằng OTP.
  void inspectPairingError(
    Uri uri,
    int statusCode,
    String bodyText, {
    String? accountKey,
  }) {
    if (statusCode != 403) return;
    final session = sessionForUriSync(uri, accountKey: accountKey);
    final bp = session != null ? basePathOf(session.proxyBaseUrl) : '';
    final controlPrefix = bp.isEmpty ? '/proxy/v1/' : '$bp/v1/';
    if (uri.path.startsWith('/proxy/v1/') || uri.path.startsWith(controlPrefix)) {
      return;
    }
    try {
      final decoded = jsonDecode(bodyText);
      if (decoded is Map) {
        final code = '${decoded['code'] ?? ''}';
        if (code == 'LOCAL_PAIRING_REQUIRED' ||
            code == 'EDGE_TOKEN_MISMATCH' ||
            code == 'INVALID_LOCAL_SIGNATURE') {
          if (session != null &&
              (code == 'LOCAL_PAIRING_REQUIRED' || code == 'EDGE_TOKEN_MISMATCH')) {
            unawaited(forgetEdgeToken(session.accountKey, session.selectedNodeId));
          }
          emitAuthEvent(
            ProxyAuthEvent(
              originKey: originKeyOf(uri),
              code: code,
              message:
                  '${decoded['error'] ?? 'Cần xác nhận mã 6 số trên máy chủ local'}',
              nodeId: session?.selectedNodeId ?? '',
            ),
          );
        }
      }
    } catch (_) {}
  }

  Future<void> _persist() async {
    await SecureCredentialStore.writeVault({
      'osDeviceId': _osDeviceId,
      'ed25519Seed': _b64UrlNoPad(_ed25519Seed),
      'activeAccountByOrigin': Map<String, String>.from(_activeAccountByOrigin),
      'sessions': {
        for (final entry in _sessions.entries) entry.key: entry.value.toJson(),
      },
    });
  }

  static Future<String> _resolveOrGenerateOsDeviceId() async {
    if (SecureCredentialStore.isUsingMemoryStore) {
      return 'test-dev-${_randomHex(8)}';
    }
    if (!kIsWeb && Platform.isLinux) {
      try {
        final f = File('/etc/machine-id');
        if (await f.exists()) {
          final id = (await f.readAsString()).trim();
          if (id.isNotEmpty) return 'linux-$id';
        }
      } catch (_) {}
    }
    return 'dev-${_randomHex(16)}';
  }

  static String _b64UrlNoPad(List<int> bytes) =>
      base64UrlEncode(bytes).replaceAll('=', '');

  static String _randomHex(int byteLen) {
    final rng = Random.secure();
    final buf = StringBuffer();
    for (var i = 0; i < byteLen; i++) {
      buf.write(rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }

  static String _bytesToHex(List<int> bytes) {
    final buf = StringBuffer();
    for (final b in bytes) {
      buf.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }

  static const String _emptySha256Hex =
      'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
}
