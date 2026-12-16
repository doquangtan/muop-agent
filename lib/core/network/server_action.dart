import 'dart:convert';

import 'package:muop_agent/core/network/rest_client.dart';

/// Kết quả một thao tác ghi trên máy chủ (xóa, ẩn...). Chỉ coi là thành công khi máy chủ trả `ok: true`.
class ServerActionResult {
  const ServerActionResult({
    required this.ok,
    this.message = '',
    this.error = '',
  });

  final bool ok;
  final String message;

  /// Lý do thất bại, đã là câu tiếng Việt để hiển thị trực tiếp
  final String error;
}

/// `POST` JSON tới máy chủ và đọc `{ok, message, error}`. Mọi lỗi đều trả về [ServerActionResult] thất bại,
/// không ném ra ngoài, để giao diện luôn mở khóa được trạng thái bận.
Future<ServerActionResult> postServerAction(
  Uri uri,
  Map<String, Object?> body, {
  required String failureMessage,
}) async {
  try {
    final reply = await httpRequest(
      'POST',
      uri,
      json: body,
      timeout: const Duration(seconds: 15),
    );
    Map<String, dynamic>? map;
    try {
      final decoded = jsonDecode(reply.text);
      if (decoded is Map<String, dynamic>) map = decoded;
    } catch (_) {}
    final ok = reply.status >= 200 && reply.status < 300 && map?['ok'] == true;
    if (ok) {
      return ServerActionResult(
        ok: true,
        message: map?['message'] as String? ?? '',
      );
    }
    final serverError = map?['error'] as String? ?? '';
    return ServerActionResult(
      ok: false,
      error: serverError.isNotEmpty ? serverError : failureMessage,
    );
  } catch (_) {
    return ServerActionResult(
      ok: false,
      error: '$failureMessage (không kết nối được máy chủ)',
    );
  }
}
