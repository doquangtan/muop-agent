import 'package:muop_agent/core/config/server_config.dart';
import 'package:muop_agent/core/network/server_action.dart';

Future<ServerActionResult> restartServer(String address) => postServerAction(
  Uri.parse('${normalizeBaseUrl(address)}/api/server/restart'),
  const {},
  failureMessage: 'Không xác nhận được yêu cầu khởi động lại máy chủ.',
  timeout: const Duration(seconds: 8),
);
