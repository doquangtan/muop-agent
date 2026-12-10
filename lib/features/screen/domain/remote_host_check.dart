import 'package:muop_agent/core/config/server_config.dart';

/// Chuẩn hoá một host/IP (bỏ ngoặc vuông IPv6, phần scope `%eth0`, và chữ thường).
String _normalizeHost(String raw) {
  var h = raw.trim().toLowerCase();
  if (h.startsWith('[') && h.endsWith(']')) {
    h = h.substring(1, h.length - 1);
  }
  final pct = h.indexOf('%');
  if (pct != -1) {
    h = h.substring(0, pct);
  }
  if (h.startsWith('::ffff:')) {
    h = h.substring('::ffff:'.length);
  }
  return h;
}

/// Tách phần host từ địa chỉ server người dùng nhập hoặc URL đã chuẩn hoá.
String extractServerHost(String serverAddress) {
  final trimmed = serverAddress.trim();
  if (trimmed.isEmpty) return '';
  final uri = Uri.tryParse(normalizeBaseUrl(trimmed));
  if (uri == null || uri.host.isEmpty) return '';
  return _normalizeHost(uri.host);
}

/// Kiểm tra địa chỉ server có phải là chính máy hiện tại không
/// (`localhost`, `127.x.x.x`, `::1`, `0.0.0.0`, hoặc trùng bất kỳ IP nào của máy hiện tại).
bool isLocalHostAddress(String serverAddress, Iterable<String> localIps) {
  final host = extractServerHost(serverAddress);
  if (host.isEmpty) return true;
  if (host == 'localhost' ||
      host == '::1' ||
      host == '0.0.0.0' ||
      host.startsWith('127.')) {
    return true;
  }
  for (final ip in localIps) {
    final normalized = _normalizeHost(ip);
    if (normalized.isNotEmpty && normalized == host) {
      return true;
    }
  }
  return false;
}

/// Chỉ cho phép điều khiển chuột/bàn phím khi app đang kết nối sang thiết bị khác
/// không phải IP máy hiện tại (kiểm tra cả phía client lẫn xác nhận từ server nếu có).
bool canUseRemoteControl({
  required String serverAddress,
  required Iterable<String> localIps,
  bool? serverReportsRemote,
}) {
  if (isLocalHostAddress(serverAddress, localIps)) {
    return false;
  }
  if (serverReportsRemote != null) {
    return serverReportsRemote;
  }
  return true;
}
