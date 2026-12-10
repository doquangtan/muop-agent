import 'package:muop_agent/core/network/rest_client.dart';

/// Kết quả kiểm tra lại trạng thái xác minh tài khoản Antigravity (`POST /api/agy/verification/recheck`)
class AgyVerificationRecheckResult {
  const AgyVerificationRecheckResult({
    required this.ok,
    required this.verified,
    this.verificationUrl = '',
    this.message = '',
    this.error = '',
  });

  final bool ok;
  final bool verified;
  final String verificationUrl;
  final String message;
  final String error;

  factory AgyVerificationRecheckResult.fromJson(Map<String, dynamic> json) =>
      AgyVerificationRecheckResult(
        ok: json['ok'] == true,
        verified: json['verified'] == true,
        verificationUrl: '${json['verificationUrl'] ?? ''}',
        message: '${json['message'] ?? ''}',
        error: '${json['error'] ?? ''}',
      );
}

/// Gọi server kiểm tra lại xem tài khoản agy đã xác minh xong chưa và lấy link xác minh mới nhất nếu còn cần.
Future<AgyVerificationRecheckResult> recheckAgyVerification(
  String serverAddress,
) async {
  try {
    final (status, body) = await restRequest(
      serverAddress,
      'POST',
      '/api/agy/verification/recheck',
      timeout: const Duration(seconds: 30),
    );
    if (status == 200) {
      return AgyVerificationRecheckResult.fromJson(body);
    }
    return AgyVerificationRecheckResult(
      ok: false,
      verified: false,
      error: '${body['error'] ?? 'Máy chủ trả lỗi HTTP $status'}',
    );
  } catch (e) {
    return AgyVerificationRecheckResult(
      ok: false,
      verified: false,
      error: 'Không kết nối được máy chủ để kiểm tra lại: $e',
    );
  }
}
