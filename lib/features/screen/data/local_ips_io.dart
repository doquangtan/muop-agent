import 'dart:io';

/// Liệt kê toàn bộ địa chỉ IP của máy đang chạy app (cả loopback lẫn LAN/VPN) để chặn tự điều khiển.
Future<List<String>> readLocalIpAddresses() async {
  final ips = <String>[];
  try {
    final interfaces = await NetworkInterface.list(includeLoopback: true);
    for (final iface in interfaces) {
      for (final addr in iface.addresses) {
        final ip = addr.address.trim();
        if (ip.isNotEmpty && !ips.contains(ip)) {
          ips.add(ip);
        }
      }
    }
  } catch (_) {}
  return ips;
}
