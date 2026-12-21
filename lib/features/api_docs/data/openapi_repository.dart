import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/proxy_auth_session.dart';
import 'package:muop_agent/features/api_docs/data/openapi_fallback_spec.dart';
import 'package:muop_agent/features/api_docs/domain/openapi_models.dart';

class OpenApiLoadResult {
  const OpenApiLoadResult({
    this.document,
    this.error = '',
    this.statusCode,
    this.isFallback = false,
  });

  final OpenApiDocument? document;
  final String error;
  final int? statusCode;
  final bool isFallback;

  bool get ok => document != null && error.isEmpty;
}

class OpenApiExecuteResult {
  const OpenApiExecuteResult({
    required this.ok,
    required this.statusCode,
    required this.durationMs,
    required this.body,
    required this.contentType,
    this.error = '',
  });

  final bool ok;
  final int statusCode;
  final int durationMs;
  final String body;
  final String contentType;
  final String error;
}

class OpenApiRepository {
  OpenApiRepository({http.Client? client}) : _client = client ?? http.Client();

  final http.Client _client;

  Future<OpenApiLoadResult> fetchSpec(String serverAddress) async {
    final baseUrl = normalizeBaseUrl(serverAddress);
    if (baseUrl.isEmpty) {
      return const OpenApiLoadResult(
        error: 'Chưa cấu hình địa chỉ máy chủ.',
      );
    }

    final uri = Uri.parse('$baseUrl/api/openapi.json');
    try {
      var headers =
          await ProxyAuthSession.instance.signedHeadersFor('GET', uri);
      var resp = await _client
          .get(uri, headers: headers)
          .timeout(const Duration(seconds: 8));
      if (resp.statusCode == 401 &&
          await ProxyAuthSession.instance.refreshAccessToken(uri)) {
        headers = await ProxyAuthSession.instance.signedHeadersFor('GET', uri);
        resp = await _client
            .get(uri, headers: headers)
            .timeout(const Duration(seconds: 8));
      }
      if (resp.statusCode == 403) {
        ProxyAuthSession.instance.inspectPairingError(
          uri,
          403,
          utf8.decode(resp.bodyBytes, allowMalformed: true),
        );
      }
      if (resp.statusCode == 404) {
        return OpenApiLoadResult(
          document: OpenApiFallbackSpec.build(baseUrl),
          statusCode: 404,
          isFallback: true,
        );
      }
      if (resp.statusCode != 200) {
        return OpenApiLoadResult(
          statusCode: resp.statusCode,
          error: 'Máy chủ trả về HTTP ${resp.statusCode}.',
        );
      }
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      if (decoded is! Map<String, dynamic>) {
        return const OpenApiLoadResult(
          error: 'Dữ liệu OpenAPI trả về không đúng định dạng JSON object.',
        );
      }
      return OpenApiLoadResult(document: OpenApiDocument.fromJson(decoded));
    } on TimeoutException {
      return const OpenApiLoadResult(
        error: 'Hết thời gian chờ khi tải /api/openapi.json từ máy chủ.',
      );
    } catch (e) {
      return OpenApiLoadResult(
        error: 'Không kết nối được tới $baseUrl: $e',
      );
    }
  }

  Future<OpenApiExecuteResult> executeOperation(
    String serverAddress,
    OpenApiOperation op, {
    Map<String, String> queryValues = const {},
    Map<String, String> pathValues = const {},
    String body = '',
  }) async {
    final baseUrl = normalizeBaseUrl(serverAddress);
    var resolvedPath = op.path;
    final queryParams = <String, String>{};

    for (final p in op.parameters) {
      if (p.location == 'path') {
        final v = (pathValues[p.name] ?? '').trim();
        if (v.isEmpty) {
          return OpenApiExecuteResult(
            ok: false,
            statusCode: 0,
            durationMs: 0,
            body: '',
            contentType: '',
            error: 'Thiếu tham số đường dẫn "${p.name}".',
          );
        }
        resolvedPath = resolvedPath.replaceAll(
          '{${p.name}}',
          Uri.encodeComponent(v),
        );
      } else if (p.location == 'query') {
        final v = (queryValues[p.name] ?? '').trim();
        if (v.isNotEmpty) {
          queryParams[p.name] = v;
        }
      }
    }

    final uri = Uri.parse('$baseUrl$resolvedPath').replace(
      queryParameters: queryParams.isEmpty ? null : queryParams,
    );
    final sw = Stopwatch()..start();

    try {
      Uint8List? bodyBytes;
      if (op.method != 'GET' && body.trim().isNotEmpty) {
        bodyBytes = Uint8List.fromList(utf8.encode(body));
      }
      Future<http.Response> sendOnce() async {
        final request = http.Request(op.method, uri);
        if (bodyBytes != null) {
          request.headers['Content-Type'] = op.requestBodyMime.isNotEmpty
              ? op.requestBodyMime
              : 'application/json';
          request.bodyBytes = bodyBytes;
        }
        request.headers.addAll(
          await ProxyAuthSession.instance.signedHeadersFor(
            op.method,
            uri,
            bodyBytes: bodyBytes,
          ),
        );
        final streamed = await _client
            .send(request)
            .timeout(const Duration(seconds: 15));
        return http.Response.fromStream(streamed);
      }

      var resp = await sendOnce();
      if (resp.statusCode == 401 &&
          await ProxyAuthSession.instance.refreshAccessToken(uri)) {
        resp = await sendOnce();
      }
      if (resp.statusCode == 403) {
        ProxyAuthSession.instance.inspectPairingError(
          uri,
          403,
          utf8.decode(resp.bodyBytes, allowMalformed: true),
        );
      }
      sw.stop();

      final ct = resp.headers['content-type'] ?? '';
      String displayBody;
      if (ct.contains('image/') || ct.contains('octet-stream')) {
        displayBody = '<Dữ liệu nhị phân ${resp.bodyBytes.length} bytes ($ct)>';
      } else {
        final rawText = utf8.decode(resp.bodyBytes, allowMalformed: true);
        try {
          final parsed = jsonDecode(rawText);
          displayBody = const JsonEncoder.withIndent('  ').convert(parsed);
        } catch (_) {
          displayBody = rawText;
        }
      }

      return OpenApiExecuteResult(
        ok: resp.statusCode >= 200 && resp.statusCode < 300,
        statusCode: resp.statusCode,
        durationMs: sw.elapsedMilliseconds,
        body: displayBody,
        contentType: ct,
      );
    } on TimeoutException {
      sw.stop();
      return OpenApiExecuteResult(
        ok: false,
        statusCode: 0,
        durationMs: sw.elapsedMilliseconds,
        body: '',
        contentType: '',
        error: 'Quá giờ (timeout 15s) khi gọi ${op.method} ${op.path}.',
      );
    } catch (e) {
      sw.stop();
      return OpenApiExecuteResult(
        ok: false,
        statusCode: 0,
        durationMs: sw.elapsedMilliseconds,
        body: '',
        contentType: '',
        error: 'Lỗi gọi API: $e',
      );
    }
  }
}
