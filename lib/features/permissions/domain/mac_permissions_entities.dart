/// Một quyền macOS của máy chủ (Ghi màn hình, Trợ năng...) theo `GET /api/permissions/status`.
class MacPermissionItem {
  const MacPermissionItem({
    required this.id,
    required this.label,
    required this.hint,
    required this.granted,
    required this.canRequest,
  });

  final String id;
  final String label;
  final String hint;
  final bool granted;

  /// Có hộp thoại hệ thống để hỏi quyền. Không có thì chỉ mở được trang Cài đặt.
  final bool canRequest;

  factory MacPermissionItem.fromJson(Map<String, dynamic> m) =>
      MacPermissionItem(
        id: '${m['id'] ?? ''}',
        label: '${m['label'] ?? ''}',
        hint: '${m['hint'] ?? ''}',
        granted: m['granted'] == true,
        canRequest: m['canRequest'] == true,
      );
}

/// Báo cáo quyền. `supported == false` khi máy chủ không chạy trên macOS.
class MacPermissionsReport {
  const MacPermissionsReport({
    required this.supported,
    required this.platform,
    required this.items,
  });

  final bool supported;
  final String platform;
  final List<MacPermissionItem> items;

  factory MacPermissionsReport.fromJson(Map<String, dynamic> m) {
    final raw = m['items'];
    final items = raw is List
        ? raw
              .whereType<Map>()
              .map(
                (e) => MacPermissionItem.fromJson(Map<String, dynamic>.from(e)),
              )
              .toList()
        : <MacPermissionItem>[];
    return MacPermissionsReport(
      supported: m['supported'] == true,
      platform: '${m['platform'] ?? ''}',
      items: items,
    );
  }
}
