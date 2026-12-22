/// Cấu hình mặc định và chuẩn hoá địa chỉ của Rust Server
library;

import 'package:flutter/foundation.dart' show kIsWeb;

const int defaultBridgePort = 8787;
const String defaultPublicProxyUrl = 'https://agents.muop.vn/proxy';

/// Địa chỉ server mặc định. Trên web là máy đang phục vụ trang (cổng API 8787 cùng IP),
/// vì web được mở từ máy chủ ở cổng 8788; các nền tảng khác là localhost.
String get defaultHostAddress {
  if (kIsWeb) {
    final host = Uri.base.host;
    if (host.isNotEmpty) return '$host:$defaultBridgePort';
  }
  return 'localhost:$defaultBridgePort';
}

/// Danh sách model ban đầu trước khi có metadata đầu tiên. Model Claude cố định;
/// model Antigravity (`agy:`) lấy động từ server (`agy models`);
/// model OpenAI Codex (`codex:`) chỉ xuất hiện trong metadata sau khi đã đăng nhập.
/// - `claude-cli:<model-id>` → Claude Code CLI (`claude --model <model-id>`, ID đầy đủ có version)
/// - `codex:<model-id>[-<effort>]` → OpenAI Codex (`codex app-server`)
const List<String> defaultModels = [
  'claude-cli:claude-sonnet-5-5',
  'claude-cli:claude-opus-5-5',
  'claude-cli:claude-haiku-5-5',
];

const List<String> defaultAgents = [
  'Coordinator',
  'erp-server-agent',
  'erp-app-agent',
  'erp-contract-verifier',
];

/// Chuẩn hoá địa chỉ người dùng nhập thành `http://host:port` hoặc `https://host[:port]`.
/// Với `https://` không ghi cổng sẽ giữ nguyên cổng chuẩn 443 (không tự gắn `:8787`).
String normalizeBaseUrl(String input) {
  var trimmed = input.trim();
  if (trimmed.isEmpty) {
    trimmed = defaultHostAddress;
  }
  if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
    trimmed = 'http://$trimmed';
  }
  if (trimmed.endsWith('/')) {
    trimmed = trimmed.substring(0, trimmed.length - 1);
  }
  final uri = Uri.tryParse(trimmed);
  if (uri != null && !uri.hasPort && uri.scheme == 'http') {
    return '${uri.scheme}://${uri.host}:$defaultBridgePort${uri.path}';
  }
  return trimmed;
}

/// Rút gọn bất kỳ URL nào về dạng origin `scheme://host[:port]` để làm khóa lưu phiên Proxy
String originKeyOf(Uri uri) {
  final defaultPort = uri.scheme == 'https' ? 443 : 80;
  final portPart = uri.hasPort && uri.port != defaultPort ? ':${uri.port}' : '';
  return '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}$portPart';
}

/// Rút trích tiền tố đường dẫn chuẩn hóa từ URL gốc (VD: `https://agents.muop.vn/proxy` -> `'/proxy'`,
/// còn `https://proxy.example.com` -> `''`).
String basePathOf(String baseUrl) {
  final uri = Uri.tryParse(normalizeBaseUrl(baseUrl));
  if (uri == null) return '';
  final p = uri.path.replaceAll(RegExp(r'^/+|/+$'), '');
  return p.isEmpty ? '' : '/$p';
}

/// Ghép tuyến điều khiển Proxy `v1` không bị nhân đôi tiền tố `/proxy`:
/// - `https://agents.muop.vn/proxy` + `/auth/google/start` -> `https://agents.muop.vn/proxy/v1/auth/google/start`
/// - `https://proxy.example.com`    + `/auth/google/start` -> `https://proxy.example.com/proxy/v1/auth/google/start`
Uri proxyControlUri(String proxyAddress, String v1Path) {
  final base = normalizeBaseUrl(proxyAddress);
  final suffix = v1Path.startsWith('/') ? v1Path : '/$v1Path';
  final bp = basePathOf(base);
  if (bp.isNotEmpty) {
    return Uri.parse('$base/v1$suffix');
  }
  return Uri.parse('$base/proxy/v1$suffix');
}

/// Cắt bỏ tiền tố đường dẫn Proxy (VD: `/proxy`) để lấy đúng đường dẫn mà máy chủ local nhận sau Yamux
/// (phục vụ kiểm tra tuyến ghép cặp và tính chữ ký Ed25519 Lớp 4 khớp 100% với local server).
String localPathOfProxyUri(Uri uri, String proxyBaseUrl) {
  final bp = basePathOf(proxyBaseUrl);
  if (bp.isNotEmpty && uri.path.startsWith(bp)) {
    final rest = uri.path.substring(bp.length);
    if (rest.isEmpty) return '/';
    if (rest.startsWith('/')) return rest;
  }
  return uri.path;
}

/// Tách `origin` và `path` cho `socket_io_client` để giữ nguyên namespace `'/'` khi server chạy dưới tiền tố
/// đường dẫn (VD: `https://agents.muop.vn/proxy` -> `origin: 'https://agents.muop.vn'`, `path: '/proxy/socket.io/'`).
({String origin, String path}) socketIoEndpointFor(String baseUrl) {
  final normalized = normalizeBaseUrl(baseUrl);
  final uri = Uri.tryParse(normalized);
  if (uri == null) {
    return (origin: normalized, path: '/socket.io/');
  }
  final bp = basePathOf(normalized);
  return (
    origin: originKeyOf(uri),
    path: bp.isEmpty ? '/socket.io/' : '$bp/socket.io/',
  );
}
