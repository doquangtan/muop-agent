/// Tiến trình tải: [total] < 0 khi chưa biết kích thước (đang chuẩn bị ở server)
class DownloadProgress {
  const DownloadProgress(this.received, this.total);

  final int received;
  final int total;

  /// 0..1, hoặc null khi chưa biết tổng (hiện thanh chạy vô định)
  double? get fraction =>
      total > 0 ? (received / total).clamp(0.0, 1.0).toDouble() : null;
}

/// Dung lượng gọn cho hiển thị (B / KB / MB / GB)
String formatDownloadSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}
