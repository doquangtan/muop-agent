import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/proxy_auth_session.dart';

/// Phản hồi HTTP tối thiểu (mã trạng thái + thân nhị phân). Dùng `package:http` nên chạy được cả trên web.
class HttpReply {
  const HttpReply(this.status, this.bytes, [this.headers = const {}]);

  final int status;
  final Uint8List bytes;

  /// Header phản hồi, tên viết thường (ví dụ `x-frame-seq`)
  final Map<String, String> headers;

  /// Thân dạng UTF-8. Không dùng `Response.body` của package:http vì nó đọc theo latin1 khi thiếu charset.
  String get text => utf8.decode(bytes, allowMalformed: true);
}

final http.Client _httpClient = http.Client();

/// Gọi HTTP tới Rust Server (hoặc Proxy nếu địa chỉ đã đăng nhập Proxy).
/// Tự gắn đủ 6 header bảo mật (Bearer + X-Muop-Node + Edge_Token + Ed25519),
/// tự động refresh Access Token 1 lần khi gặp 401 và phát sự kiện khi cần ghép cặp 6 số OTP local.
Future<HttpReply> httpRequest(
  String method,
  Uri uri, {
  Object? json,
  Map<String, String>? extraHeaders,
  Duration timeout = const Duration(seconds: 15),
  String? proxyAccountKey,
}) async {
  final bodyBytes =
      json != null ? Uint8List.fromList(utf8.encode(jsonEncode(json))) : null;

  Future<HttpReply> sendOnce() async {
    final req = http.Request(method, uri);
    final authHeaders = await ProxyAuthSession.instance.signedHeadersFor(
      method,
      uri,
      bodyBytes: bodyBytes,
      accountKey: proxyAccountKey,
    );
    req.headers.addAll(authHeaders);
    if (extraHeaders != null) req.headers.addAll(extraHeaders);
    if (bodyBytes != null) {
      req.headers['content-type'] = 'application/json; charset=utf-8';
      req.bodyBytes = bodyBytes;
    }
    final streamed = await _httpClient.send(req).timeout(timeout);
    final resp = await http.Response.fromStream(streamed).timeout(timeout);
    final headers = {
      for (final e in resp.headers.entries) e.key.toLowerCase(): e.value,
    };
    return HttpReply(resp.statusCode, resp.bodyBytes, headers);
  }

  var reply = await sendOnce();
  if (reply.status == 401 && !_isProxyAuthPath(uri)) {
    final refreshed = await ProxyAuthSession.instance.refreshAccessToken(
      uri,
      accountKey: proxyAccountKey,
    );
    if (refreshed) {
      reply = await sendOnce();
    }
  }
  ProxyAuthSession.instance.inspectPairingError(
    uri,
    reply.status,
    reply.text,
    accountKey: proxyAccountKey,
  );
  return reply;
}

bool _isProxyAuthPath(Uri uri) =>
    uri.path.startsWith('/proxy/v1/auth/') ||
    uri.path.contains('/v1/auth/');

/// Mở luồng GET (dùng để tải file theo khối). Tự gắn đủ header bảo mật nếu đi qua Proxy,
/// tự refresh Access Token 1 lần khi gặp 401 và phát cảnh báo ghép cặp khi gặp 403.
Future<http.StreamedResponse> httpOpenStream(Uri uri) async {
  Future<http.StreamedResponse> openOnce() async {
    final req = http.Request('GET', uri);
    final authHeaders =
        await ProxyAuthSession.instance.signedHeadersFor('GET', uri);
    req.headers.addAll(authHeaders);
    return _httpClient.send(req);
  }

  var resp = await openOnce();
  if (resp.statusCode == 401 && !_isProxyAuthPath(uri)) {
    await resp.stream.drain<void>();
    final refreshed = await ProxyAuthSession.instance.refreshAccessToken(uri);
    if (refreshed) {
      resp = await openOnce();
    }
  }
  if (resp.statusCode == 403) {
    final bytes = await resp.stream.toBytes();
    final text = utf8.decode(bytes, allowMalformed: true);
    ProxyAuthSession.instance.inspectPairingError(uri, resp.statusCode, text);
    return http.StreamedResponse(
      Stream.value(bytes),
      resp.statusCode,
      contentLength: bytes.length,
      request: resp.request,
      headers: resp.headers,
      isRedirect: resp.isRedirect,
      persistentConnection: resp.persistentConnection,
      reasonPhrase: resp.reasonPhrase,
    );
  }
  return resp;
}

/// Gọi REST tới Rust Server. Trả về (mã HTTP, JSON). Mảng JSON được bọc thành `{'items': [...]}`.
Future<(int, Map<String, dynamic>)> restRequest(
  String address,
  String method,
  String path, {
  Map<String, dynamic>? body,
  Duration timeout = const Duration(seconds: 15),
}) async {
  final baseUrl = normalizeBaseUrl(address);
  final reply = await httpRequest(
    method,
    Uri.parse('$baseUrl$path'),
    json: body,
    timeout: timeout,
  );
  final decoded = reply.text.isEmpty ? <String, dynamic>{} : jsonDecode(reply.text);
  if (decoded is List) {
    return (reply.status, {'items': decoded});
  }
  return (reply.status, Map<String, dynamic>.from(decoded as Map));
}

/// GET một endpoint trả dữ liệu nhị phân (file tải xuống). Ném lỗi kèm thông báo của server nếu không phải 200.
Future<Uint8List> restGetBytes(
  String address,
  String path, {
  Duration timeout = const Duration(minutes: 5),
}) async {
  final baseUrl = normalizeBaseUrl(address);
  final reply = await httpRequest(
    'GET',
    Uri.parse('$baseUrl$path'),
    timeout: timeout,
  );
  if (reply.status != 200) {
    var message = 'Lỗi ${reply.status}';
    try {
      final json = jsonDecode(reply.text);
      if (json is Map && json['error'] is String) {
        message = json['error'] as String;
      }
    } catch (_) {}
    throw Exception(message);
  }
  return reply.bytes;
}

/// GET một endpoint JSON; trả null nếu lỗi hoặc không phải 200
Future<Map<String, dynamic>?> restGetJson(
  String address,
  String path, {
  Duration timeout = const Duration(seconds: 6),
}) async {
  final baseUrl = normalizeBaseUrl(address);
  try {
    final reply = await httpRequest(
      'GET',
      Uri.parse('$baseUrl$path'),
      timeout: timeout,
    );
    if (reply.status == 200) {
      final map = jsonDecode(reply.text);
      if (map is Map) return Map<String, dynamic>.from(map);
    }
  } catch (_) {}
  return null;
}
