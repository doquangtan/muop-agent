import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/proxy_auth_session.dart';
import 'package:muop_agent/core/network/rest_client.dart';

class GoogleStartResult {
  const GoogleStartResult({
    required this.flowId,
    required this.authorizeUrl,
    required this.codeVerifier,
  });

  final String flowId;
  final String authorizeUrl;
  final String codeVerifier;
}

class TotpCompleteResult {
  const TotpCompleteResult({
    required this.session,
    required this.nodes,
    this.recoveryCodes = const [],
  });

  final ProxySessionRecord session;
  final List<ProxyNodeItem> nodes;
  final List<String> recoveryCodes;
}

class LocalOtpPendingView {
  const LocalOtpPendingView({
    required this.challengeId,
    required this.otpCode,
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.email,
    required this.actorIp,
    required this.remainingSecs,
  });

  final String challengeId;
  final String otpCode;
  final String deviceId;
  final String deviceName;
  final String platform;
  final String email;
  final String actorIp;
  final int remainingSecs;

  factory LocalOtpPendingView.fromJson(Map<String, dynamic> m) =>
      LocalOtpPendingView(
        challengeId: '${m['challengeId'] ?? ''}',
        otpCode: '${m['otpCode'] ?? ''}',
        deviceId: '${m['deviceId'] ?? ''}',
        deviceName: '${m['deviceName'] ?? ''}',
        platform: '${m['platform'] ?? ''}',
        email: '${m['email'] ?? ''}',
        actorIp: '${m['actorIp'] ?? ''}',
        remainingSecs: (m['remainingSecs'] as num?)?.toInt() ?? 0,
      );
}

class LocalTrustedDeviceItem {
  const LocalTrustedDeviceItem({
    required this.deviceId,
    required this.name,
    required this.platform,
    required this.email,
    required this.pairedAt,
  });

  final String deviceId;
  final String name;
  final String platform;
  final String email;
  final int pairedAt;

  factory LocalTrustedDeviceItem.fromJson(Map<String, dynamic> m) =>
      LocalTrustedDeviceItem(
        deviceId: '${m['deviceId'] ?? ''}',
        name: '${m['name'] ?? ''}',
        platform: '${m['platform'] ?? ''}',
        email: '${m['email'] ?? ''}',
        pairedAt: (m['pairedAt'] as num?)?.toInt() ?? 0,
      );
}

class LocalProxyStatusView {
  const LocalProxyStatusView({
    required this.configured,
    required this.enabled,
    required this.connected,
    required this.proxyUrl,
    required this.nodeId,
    required this.nodeName,
    required this.ownerEmail,
    this.lastError = '',
  });

  final bool configured;
  final bool enabled;
  final bool connected;
  final String proxyUrl;
  final String nodeId;
  final String nodeName;
  final String ownerEmail;
  final String lastError;

  factory LocalProxyStatusView.fromJson(Map<String, dynamic> m) =>
      LocalProxyStatusView(
        configured: m['configured'] == true,
        enabled: m['enabled'] == true,
        connected: m['connected'] == true,
        proxyUrl: '${m['proxyUrl'] ?? ''}',
        nodeId: '${m['nodeId'] ?? ''}',
        nodeName: '${m['nodeName'] ?? ''}',
        ownerEmail: '${m['ownerEmail'] ?? ''}',
        lastError: '${m['lastError'] ?? ''}',
      );
}

class AdminUserItem {
  const AdminUserItem({
    required this.userId,
    required this.email,
    required this.displayName,
    required this.role,
    required this.totpEnabled,
    required this.canAttachNode,
    required this.maxNodes,
    required this.disabled,
  });

  final String userId;
  final String email;
  final String displayName;
  final String role;
  final bool totpEnabled;
  final bool canAttachNode;
  final int maxNodes;
  final bool disabled;

  factory AdminUserItem.fromJson(Map<String, dynamic> m) => AdminUserItem(
        userId: '${m['userId'] ?? ''}',
        email: '${m['email'] ?? ''}',
        displayName: '${m['displayName'] ?? ''}',
        role: '${m['role'] ?? 'user'}',
        totpEnabled: m['totpEnabled'] == true,
        canAttachNode: m['canAttachNode'] == true,
        maxNodes: (m['maxNodes'] as num?)?.toInt() ?? 0,
        disabled: m['disabledAt'] != null,
      );
}

/// Lớp giao tiếp API cho luồng đăng nhập Proxy 3 lớp, ghép cặp 6 số OTP local và quản trị `super_admin`.
class ProxyAuthApi {
  const ProxyAuthApi();

  String _platformName() {
    if (kIsWeb) return 'web';
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isLinux) return 'linux';
    if (Platform.isWindows) return 'windows';
    return 'native';
  }

  Map<String, dynamic> _decodeMap(HttpReply reply) {
    if (reply.text.trim().isEmpty) return <String, dynamic>{};
    final decoded = jsonDecode(reply.text);
    return decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
  }

  String _errorOf(Map<String, dynamic> body, int status, String fallback) {
    final msg = '${body['error'] ?? ''}'.trim();
    return msg.isNotEmpty ? msg : '$fallback (HTTP $status)';
  }

  Future<GoogleStartResult> startGoogleLogin(
    String proxyAddress, {
    String deviceName = '',
    String redirectScheme = '',
  }) async {
    final base = normalizeBaseUrl(proxyAddress);
    final pkce = await ProxyAuthSession.generatePkcePair();
    final reply = await httpRequest(
      'POST',
      proxyControlUri(base, '/auth/google/start'),
      json: {
        'codeChallenge': pkce.challenge,
        'deviceName': deviceName.trim().isEmpty
            ? 'Muop ${_platformName()}'
            : deviceName.trim(),
        'platform': _platformName(),
        if (redirectScheme.trim().isNotEmpty)
          'redirectScheme': redirectScheme.trim(),
      },
    );
    final body = _decodeMap(reply);
    if (reply.status != 200 || body['ok'] != true) {
      throw Exception(_errorOf(body, reply.status, 'Không khởi tạo được Google Login'));
    }
    return GoogleStartResult(
      flowId: '${body['flowId'] ?? ''}',
      authorizeUrl: '${body['authorizeUrl'] ?? ''}',
      codeVerifier: pkce.verifier,
    );
  }

  Future<TotpCompleteResult> completeTotp(
    String proxyAddress, {
    required String mfaChallengeToken,
    required String codeVerifier,
    required String totpCode,
    required bool isEnroll,
  }) async {
    final base = normalizeBaseUrl(proxyAddress);
    final path = isEnroll ? '/auth/totp/enroll' : '/auth/totp/verify';
    final reply = await httpRequest(
      'POST',
      proxyControlUri(base, path),
      json: {
        'mfaChallengeToken': mfaChallengeToken.trim(),
        'codeVerifier': codeVerifier.trim(),
        'totpCode': totpCode.trim(),
      },
    );
    final body = _decodeMap(reply);
    if (reply.status != 200 || body['ok'] != true) {
      throw Exception(_errorOf(body, reply.status, 'Xác thực TOTP thất bại'));
    }
    final user = (body['user'] as Map?)?.cast<String, dynamic>() ?? const {};
    final nodes = <ProxyNodeItem>[
      if (body['nodes'] is List)
        for (final n in body['nodes'] as List)
          if (n is Map) ProxyNodeItem.fromJson(n.cast<String, dynamic>()),
    ];
    final uri = Uri.parse(base);
    final selected = nodes.isNotEmpty ? nodes.first.nodeId : '';
    final nodeNames = <String, String>{
      for (final n in nodes)
        if (n.nodeId.isNotEmpty && n.name.isNotEmpty) n.nodeId: n.name,
    };
    final session = ProxySessionRecord(
      originKey: originKeyOf(uri),
      proxyBaseUrl: base,
      deviceId: '${body['deviceId'] ?? ''}',
      accessToken: '${body['accessToken'] ?? ''}',
      refreshToken: '${body['refreshToken'] ?? ''}',
      userId: '${user['userId'] ?? ''}',
      email: '${user['email'] ?? ''}',
      displayName: '${user['displayName'] ?? ''}',
      role: '${user['role'] ?? 'user'}',
      canAttachNode: user['canAttachNode'] == true,
      maxNodes: (user['maxNodes'] as num?)?.toInt() ?? 0,
      selectedNodeId: selected,
      edgeTokensByNode: const {},
      nodeNamesByNode: nodeNames,
    );
    await ProxyAuthSession.instance.saveSession(session);
    final recoveryCodes = <String>[
      if (body['recoveryCodes'] is List)
        for (final c in body['recoveryCodes'] as List) '$c',
    ];
    return TotpCompleteResult(
      session: session,
      nodes: nodes,
      recoveryCodes: recoveryCodes,
    );
  }

  Future<List<ProxyNodeItem>> fetchMyNodes(
    String proxyAddress, {
    String? accountKey,
  }) async {
    final base = normalizeBaseUrl(proxyAddress);
    final reply = await httpRequest(
      'GET',
      proxyControlUri(base, '/nodes'),
      proxyAccountKey: accountKey,
    );
    final body = _decodeMap(reply);
    if (reply.status != 200 || body['ok'] != true) {
      throw Exception(_errorOf(body, reply.status, 'Không tải được danh sách máy'));
    }
    final list = <ProxyNodeItem>[
      if (body['nodes'] is List)
        for (final n in body['nodes'] as List)
          if (n is Map) ProxyNodeItem.fromJson(n.cast<String, dynamic>()),
    ];
    final names = <String, String>{
      for (final n in list)
        if (n.nodeId.isNotEmpty && n.name.isNotEmpty) n.nodeId: n.name,
    };
    await ProxyAuthSession.instance.updateNodeNames(
      base,
      names,
      accountKey: accountKey,
    );
    return list;
  }

  Future<ProxySessionRecord?> refreshMe(
    String proxyAddress, {
    String? accountKey,
  }) async {
    final base = normalizeBaseUrl(proxyAddress);
    final cur = await ProxyAuthSession.instance.sessionForAddress(
      base,
      accountKey: accountKey,
    );
    if (cur == null) return null;
    final reply = await httpRequest(
      'GET',
      proxyControlUri(base, '/auth/me'),
      proxyAccountKey: cur.accountKey,
    );
    final body = _decodeMap(reply);
    if (reply.status != 200 || body['ok'] != true) return cur;
    final user = (body['user'] as Map?)?.cast<String, dynamic>() ?? const {};
    final updated = cur.copyWith(
      email: '${user['email'] ?? cur.email}',
      displayName: '${user['displayName'] ?? cur.displayName}',
      role: '${user['role'] ?? cur.role}',
      canAttachNode: user['canAttachNode'] == true,
      maxNodes: (user['maxNodes'] as num?)?.toInt() ?? cur.maxNodes,
    );
    await ProxyAuthSession.instance.saveSession(updated, setActive: false);
    return updated;
  }

  Future<void> logoutProxy(
    String proxyAddress, {
    String? accountKey,
  }) async {
    final base = normalizeBaseUrl(proxyAddress);
    try {
      await httpRequest(
        'POST',
        proxyControlUri(base, '/auth/logout'),
        proxyAccountKey: accountKey,
      );
    } catch (_) {}
    await ProxyAuthSession.instance.clearSession(
      base,
      accountKey: accountKey,
    );
  }

  /// Bước 3a: Yêu cầu máy local sinh mã 6 số OTP hiển thị tại chỗ
  Future<String> requestLocalOtpChallenge(
    String proxyAddress,
    String nodeId, {
    String deviceName = '',
    String? accountKey,
  }) async {
    final base = normalizeBaseUrl(proxyAddress);
    await ProxyAuthSession.instance.selectNode(
      base,
      nodeId,
      accountKey: accountKey,
    );
    final osId = await ProxyAuthSession.instance.getOsDeviceId();
    final pubKey = await ProxyAuthSession.instance.getEd25519PublicKeyB64();
    final reply = await httpRequest(
      'POST',
      Uri.parse('$base/api/local-auth/challenge'),
      proxyAccountKey: accountKey,
      json: {
        'deviceName': deviceName.trim().isEmpty
            ? 'Muop ${_platformName()}'
            : deviceName.trim(),
        'platform': _platformName(),
        'osDeviceId': osId,
        'ed25519Pubkey': pubKey,
      },
    );
    final body = _decodeMap(reply);
    if (reply.status != 200 || body['ok'] != true) {
      throw Exception(
        _errorOf(body, reply.status, 'Không gửi được yêu cầu mã 6 số tới máy local'),
      );
    }
    return '${body['challengeId'] ?? ''}';
  }

  /// Bước 3b: Gửi 6 số OTP đọc từ màn hình máy local + chữ ký Ed25519 PoP -> nhận & lưu `Edge_Token` (`mpet_...`)
  Future<String> verifyLocalOtp(
    String proxyAddress,
    String nodeId, {
    required String challengeId,
    required String otpCode,
    String? accountKey,
  }) async {
    final base = normalizeBaseUrl(proxyAddress);
    await ProxyAuthSession.instance.selectNode(
      base,
      nodeId,
      accountKey: accountKey,
    );
    final cleanOtp = otpCode.replaceAll(RegExp(r'\D'), '');
    final proof = await ProxyAuthSession.instance
        .signLocalOtpProof(challengeId, cleanOtp);
    final reply = await httpRequest(
      'POST',
      Uri.parse('$base/api/local-auth/verify'),
      proxyAccountKey: accountKey,
      json: {
        'challengeId': challengeId,
        'otpCode': cleanOtp,
        'proofSignature': proof,
      },
    );
    final body = _decodeMap(reply);
    if (reply.status != 200 || body['ok'] != true) {
      throw Exception(_errorOf(body, reply.status, 'Xác nhận mã 6 số thất bại'));
    }
    final edgeToken = '${body['edgeToken'] ?? ''}'.trim();
    if (edgeToken.isEmpty) {
      throw Exception('Máy chủ không trả về Edge Token');
    }
    await ProxyAuthSession.instance.saveEdgeToken(
      base,
      nodeId,
      edgeToken,
      accountKey: accountKey,
    );
    return edgeToken;
  }

  // ==================== Superadmin API ====================

  Future<List<AdminUserItem>> adminListUsers(
    String proxyAddress, {
    String? filter,
  }) async {
    final base = normalizeBaseUrl(proxyAddress);
    final q = filter != null && filter.isNotEmpty ? '?filter=$filter' : '';
    final reply =
        await httpRequest('GET', proxyControlUri(base, '/admin/users$q'));
    final body = _decodeMap(reply);
    if (reply.status != 200 || body['ok'] != true) {
      throw Exception(_errorOf(body, reply.status, 'Không tải được danh sách user'));
    }
    return <AdminUserItem>[
      if (body['users'] is List)
        for (final u in body['users'] as List)
          if (u is Map) AdminUserItem.fromJson(u.cast<String, dynamic>()),
    ];
  }

  Future<void> adminSetApproval(
    String proxyAddress,
    String userId, {
    required bool canAttachNode,
    required int maxNodes,
    required String totpCode,
  }) async {
    final base = normalizeBaseUrl(proxyAddress);
    final reply = await httpRequest(
      'POST',
      proxyControlUri(base, '/admin/users/$userId/approval'),
      json: {
        'canAttachNode': canAttachNode,
        'maxNodes': maxNodes,
        'totpCode': totpCode.trim(),
      },
    );
    final body = _decodeMap(reply);
    if (reply.status != 200 || body['ok'] != true) {
      throw Exception(_errorOf(body, reply.status, 'Không cập nhật được quyền gắn server'));
    }
  }

  Future<void> adminDisableUser(
    String proxyAddress,
    String userId, {
    required String totpCode,
  }) async {
    final base = normalizeBaseUrl(proxyAddress);
    final reply = await httpRequest(
      'POST',
      proxyControlUri(base, '/admin/users/$userId/disable'),
      json: {'totpCode': totpCode.trim()},
    );
    final body = _decodeMap(reply);
    if (reply.status != 200 || body['ok'] != true) {
      throw Exception(_errorOf(body, reply.status, 'Không khóa được tài khoản'));
    }
  }

  Future<void> adminResetTotp(
    String proxyAddress,
    String userId, {
    required String totpCode,
  }) async {
    final base = normalizeBaseUrl(proxyAddress);
    final reply = await httpRequest(
      'POST',
      proxyControlUri(base, '/admin/users/$userId/reset-totp'),
      json: {'totpCode': totpCode.trim()},
    );
    final body = _decodeMap(reply);
    if (reply.status != 200 || body['ok'] != true) {
      throw Exception(_errorOf(body, reply.status, 'Không reset được TOTP'));
    }
  }

  // ==================== Local Server Management API ====================

  Future<LocalProxyStatusView?> fetchLocalProxyStatus(String serverAddress) async {
    final base = normalizeBaseUrl(serverAddress);
    final reply = await httpRequest(
      'GET',
      Uri.parse('$base/api/proxy/status'),
      timeout: const Duration(seconds: 6),
    );
    if (reply.status != 200) return null;
    final body = _decodeMap(reply);
    if (body['ok'] != true || body['status'] is! Map) return null;
    return LocalProxyStatusView.fromJson(
      (body['status'] as Map).cast<String, dynamic>(),
    );
  }

  Future<Map<String, dynamic>> startLocalProxyLogin(
    String serverAddress, {
    required String proxyUrl,
    required String nodeName,
  }) async {
    final base = normalizeBaseUrl(serverAddress);
    final reply = await httpRequest(
      'POST',
      Uri.parse('$base/api/proxy/login/start'),
      json: {'proxyUrl': proxyUrl.trim(), 'nodeName': nodeName.trim()},
    );
    final body = _decodeMap(reply);
    if (reply.status != 200 || body['ok'] != true) {
      throw Exception(_errorOf(body, reply.status, 'Không khởi tạo được gắn máy lên Proxy'));
    }
    return (body['pendingLogin'] as Map?)?.cast<String, dynamic>() ?? const {};
  }

  Future<bool> pollLocalProxyLogin(String serverAddress) async {
    final base = normalizeBaseUrl(serverAddress);
    final reply = await httpRequest(
      'POST',
      Uri.parse('$base/api/proxy/login/poll'),
      json: const {},
    );
    final body = _decodeMap(reply);
    if (reply.status != 200 || body['ok'] != true) {
      throw Exception(_errorOf(body, reply.status, 'Gắn máy thất bại'));
    }
    return body['pending'] != true;
  }

  Future<void> toggleLocalProxy(
    String serverAddress, {
    required bool enabled,
  }) async {
    final base = normalizeBaseUrl(serverAddress);
    final reply = await httpRequest(
      'POST',
      Uri.parse('$base/api/proxy/toggle'),
      json: {'enabled': enabled},
    );
    final body = _decodeMap(reply);
    if (reply.status != 200 || body['ok'] != true) {
      throw Exception(
        _errorOf(body, reply.status, 'Không cập nhật được trạng thái tunnel'),
      );
    }
  }

  Future<void> logoutLocalProxy(String serverAddress) async {
    final base = normalizeBaseUrl(serverAddress);
    final reply = await httpRequest(
      'POST',
      Uri.parse('$base/api/proxy/logout'),
      json: const {},
    );
    final body = _decodeMap(reply);
    if (reply.status != 200 || body['ok'] != true) {
      throw Exception(_errorOf(body, reply.status, 'Không ngắt được Proxy'));
    }
  }

  Future<LocalOtpPendingView?> fetchLocalPendingOtp(String serverAddress) async {
    final base = normalizeBaseUrl(serverAddress);
    final reply = await httpRequest(
      'GET',
      Uri.parse('$base/api/local-auth/pending'),
      timeout: const Duration(seconds: 5),
    );
    if (reply.status != 200) return null;
    final body = _decodeMap(reply);
    if (body['ok'] != true || body['pending'] is! Map) return null;
    return LocalOtpPendingView.fromJson(
      (body['pending'] as Map).cast<String, dynamic>(),
    );
  }

  Future<void> rejectLocalPendingOtp(String serverAddress) async {
    final base = normalizeBaseUrl(serverAddress);
    await httpRequest(
      'POST',
      Uri.parse('$base/api/local-auth/challenge/reject'),
      json: const {},
    );
  }

  Future<List<LocalTrustedDeviceItem>> fetchLocalTrustedDevices(
    String serverAddress,
  ) async {
    final base = normalizeBaseUrl(serverAddress);
    final reply = await httpRequest(
      'GET',
      Uri.parse('$base/api/local-auth/devices'),
      timeout: const Duration(seconds: 6),
    );
    if (reply.status != 200) return const [];
    final body = _decodeMap(reply);
    return <LocalTrustedDeviceItem>[
      if (body['devices'] is List)
        for (final d in body['devices'] as List)
          if (d is Map)
            LocalTrustedDeviceItem.fromJson(d.cast<String, dynamic>()),
    ];
  }

  Future<void> revokeLocalTrustedDevice(
    String serverAddress,
    String deviceId,
  ) async {
    final base = normalizeBaseUrl(serverAddress);
    final reply = await httpRequest(
      'POST',
      Uri.parse('$base/api/local-auth/devices/revoke'),
      json: {'deviceId': deviceId},
    );
    final body = _decodeMap(reply);
    if (reply.status != 200 || body['ok'] != true) {
      throw Exception(_errorOf(body, reply.status, 'Không thu hồi được thiết bị'));
    }
  }

  Future<void> rotateLocalServerKey(String serverAddress) async {
    final base = normalizeBaseUrl(serverAddress);
    final reply = await httpRequest(
      'POST',
      Uri.parse('$base/api/local-auth/rotate-key'),
      json: const {},
    );
    final body = _decodeMap(reply);
    if (reply.status != 200 || body['ok'] != true) {
      throw Exception(_errorOf(body, reply.status, 'Không xoay được khóa máy chủ'));
    }
  }
}
